import 'dart:convert';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:sleek_circular_slider/sleek_circular_slider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Dimmer BLE',
      theme: ThemeData(
        brightness: Brightness.dark,
        primarySwatch: Colors.blue,
      ),
      home: const DeviceListScreen(),
    );
  }
}

class DeviceListScreen extends StatefulWidget {
  const DeviceListScreen({super.key});

  @override
  State<DeviceListScreen> createState() => _DeviceListScreenState();
}

class _DeviceListScreenState extends State<DeviceListScreen> {
  List<BluetoothDevice> _devices = [];
  bool _isScanning = false;

  @override
  void initState() {
    super.initState();
    _startScan();
  }

  void _startScan() async {
    setState(() => _isScanning = true);
    try {
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 5));
      FlutterBluePlus.scanResults.listen((results) {
        if (mounted) {
          setState(() {
            _devices = results.map((r) => r.device).toList();
          });
        }
      });
      await Future.delayed(const Duration(seconds: 5));
    } catch (e) {
      debugPrint("Erro no scan: $e");
    } finally {
      if (mounted) setState(() => _isScanning = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text("Dimmer BLE - Dispositivos"),
        actions: [
          if (_isScanning)
            const Center(child: Padding(
              padding: EdgeInsets.all(16.0),
              child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
            ))
          else
            IconButton(icon: const Icon(Icons.refresh), onPressed: _startScan)
        ],
      ),
      body: ListView.builder(
        itemCount: _devices.length,
        itemBuilder: (c, i) {
          final d = _devices[i];
          return ListTile(
            leading: const Icon(Icons.bluetooth),
            title: Text(d.platformName.isEmpty ? "Dispositivo Desconhecido" : d.platformName),
            subtitle: Text(d.remoteId.toString()),
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (c) => DimmerControlScreen(device: d)),
              );
            },
          );
        },
      ),
    );
  }
}

class DimmerControlScreen extends StatefulWidget {
  final BluetoothDevice device;
  const DimmerControlScreen({super.key, required this.device});

  @override
  State<DimmerControlScreen> createState() => _DimmerControlScreenState();
}

class _DimmerControlScreenState extends State<DimmerControlScreen> {
  // --- VARIÁVEIS DE ESTADO ---
  int _currentValue = 0;
  bool _isPowerOn = true;
  bool _isAuthenticated = false;
  String _activeMode = 'L';
  String _devicePassword = '1234';
  String _displayName = "";

  BluetoothCharacteristic? _rxChar;
  BluetoothCharacteristic? _txChar;
  StreamSubscription? _valueSubscription;

  final Guid serviceUuid = Guid('6E400001-B5A3-F393-E0A9-E50E24DCCA9E');
  final Guid rxUuid = Guid('6E400002-B5A3-F393-E0A9-E50E24DCCA9E');
  final Guid txUuid = Guid('6E400003-B5A3-F393-E0A9-E50E24DCCA9E');

  @override
  void initState() {
    super.initState();
    _displayName = widget.device.platformName.isEmpty ? "DIMMER" : widget.device.platformName.toUpperCase();
    _connectAndSetup();
  }

  @override
  void dispose() {
    _valueSubscription?.cancel();
    super.dispose();
  }

  // --- BANCO DE DADOS (Shared Preferences) ---
  Future<void> _saveToDatabase(String name, String pass) async {
    final prefs = await SharedPreferences.getInstance();
    List<String> list = prefs.getStringList('db_dimmers') ?? [];
    List<Map<String, dynamic>> devices = list.map((e) => json.decode(e) as Map<String, dynamic>).toList();

    devices.removeWhere((e) => e['id'] == widget.device.remoteId.toString());
    if (devices.length >= 10) devices.removeAt(0);

    devices.add({
      'id': widget.device.remoteId.toString(),
      'name': name,
      'pass': pass,
    });

    await prefs.setStringList('db_dimmers', devices.map((e) => json.encode(e)).toList());
    if (mounted) {
      setState(() {
        _displayName = name.toUpperCase();
        _devicePassword = pass;
      });
    }
  }

  Future<void> _loadPassword() async {
    final prefs = await SharedPreferences.getInstance();
    List<String> list = prefs.getStringList('db_dimmers') ?? [];
    
    String deviceId = widget.device.remoteId.toString();
    String deviceName = widget.device.platformName;
    
    bool found = false;
    for (var item in list) {
      var d = json.decode(item);
      // Verifica primeiro pelo ID e depois pelo Nome
      if (d['id'] == deviceId || (deviceName.isNotEmpty && d['name'].toString().toUpperCase() == deviceName.toUpperCase())) {
        _devicePassword = d['pass'];
        setState(() {
          _displayName = d['name'].toString().toUpperCase();
        });
        found = true;
        break;
      }
    }
    
    if (!found) {
      _devicePassword = '1234'; // Senha mestra padrão para novos dispositivos
    }
  }

  // --- COMUNICAÇÃO BLE ---
  Future<void> _connectAndSetup() async {
    await _loadPassword();
    try {
      await widget.device.connect(); // Garantir que está conectado antes de descobrir serviços
      List<BluetoothService> services = await widget.device.discoverServices();
      for (var s in services) {
        if (s.uuid == serviceUuid) {
          for (var c in s.characteristics) {
            if (c.uuid == rxUuid) _rxChar = c;
            if (c.uuid == txUuid) {
              _txChar = c;
              await _txChar!.setNotifyValue(true);
              _valueSubscription = _txChar!.onValueReceived.listen(_onDataReceived);
            }
          }
        }
      }
      _authenticate();
    } catch (e) { 
      debugPrint("Erro na conexão: $e");
      // Se falhar a conexão, tenta autenticar manualmente se não houver resposta
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted && !_isAuthenticated) _showManualAuthDialog();
      });
    }
  }

  void _authenticate() {
    if (_rxChar != null) {
      _sendCommand("p$_devicePassword");
      Future.delayed(const Duration(milliseconds: 2500), () {
        if (mounted && !_isAuthenticated) _showManualAuthDialog();
      });
    }
  }

  void _onDataReceived(List<int> data) {
    String msg = utf8.decode(data).trim();
    if (mounted) {
      setState(() {
        _isAuthenticated = true;
        if (msg.startsWith('s')) _isPowerOn = (msg.substring(1) == '1');
        else if (msg.startsWith('t')) _activeMode = msg.substring(1);
        else {
          int? val = int.tryParse(msg);
          if (val != null) _currentValue = val;
        }
      });
    }
  }

  void _sendCommand(String cmd) {
    if (_rxChar != null) {
      _rxChar!.write(cmd.codeUnits, withoutResponse: false);
    }
  }

  // --- COMPONENTES DA INTERFACE (MÉTODOS BUILDERS) ---

  Widget _buildStatusHeader() {
    return Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      Icon(_isAuthenticated ? Icons.verified : Icons.warning, color: _isAuthenticated ? Colors.green : Colors.amber, size: 16),
      const SizedBox(width: 8),
      Text(_isAuthenticated ? "AUTENTICADO" : "AGUARDANDO SENHA...", style: TextStyle(color: _isAuthenticated ? Colors.green : Colors.amber, fontSize: 12)),
    ]);
  }

  Widget _buildSlider(double size) {
    return SleekCircularSlider(
      appearance: CircularSliderAppearance(
        size: size,
        customColors: CustomSliderColors(progressBarColors: [Colors.blueAccent, Colors.cyan], trackColor: Colors.white10, shadowColor: Colors.blue),
        infoProperties: InfoProperties(mainLabelStyle: const TextStyle(color: Colors.white, fontSize: 45, fontWeight: FontWeight.w200), modifier: (v) => '${v.toInt()}%'),
      ),
      initialValue: _currentValue.toDouble(),
      onChangeEnd: (v) {
        _currentValue = v.toInt();
        _sendCommand("c${_currentValue.toString()}");
      },
    );
  }

  Widget _buildModeSelection() {
    return Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      _modeBtn("LÂMPADA", 'L'),
      const SizedBox(width: 15),
      _modeBtn("MOTOR", 'M'),
    ]);
  }

  Widget _buildPowerButton() {
    return GestureDetector(
      onTap: () {
        setState(() => _isPowerOn = !_isPowerOn);
        _sendCommand(_isPowerOn ? "s1" : "s0");
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 300),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: _isPowerOn ? Colors.green.withOpacity(0.1) : Colors.red.withOpacity(0.1),
            border: Border.all(color: _isPowerOn ? Colors.green : Colors.red, width: 3),
            boxShadow: [if(_isPowerOn) BoxShadow(color: Colors.green.withOpacity(0.3), blurRadius: 15)]
        ),
        child: Icon(Icons.power_settings_new, color: _isPowerOn ? Colors.green : Colors.red, size: 45),
      ),
    );
  }

  Widget _modeBtn(String txt, String m) {
    bool active = _activeMode == m;
    return ElevatedButton(
      style: ElevatedButton.styleFrom(
          backgroundColor: active ? Colors.blueAccent : Colors.white10,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))
      ),
      onPressed: () { setState(() => _activeMode = m); _sendCommand("t$m"); },
      child: Text(txt, style: TextStyle(color: active ? Colors.white : Colors.white54)),
    );
  }

  // --- JANELAS (MODALS & DIALOGS) ---

  void _showManualAuthDialog() {
    TextEditingController pC = TextEditingController();
    showDialog(
        context: context,
        barrierDismissible: false,
        builder: (c) => AlertDialog(
          backgroundColor: const Color(0xFF1A1A1A),
          title: const Text("Senha Incorreta", style: TextStyle(color: Colors.white)),
          content: SingleChildScrollView(
            child: TextField(
              controller: pC,
              style: const TextStyle(color: Colors.white),
              keyboardType: TextInputType.number,
              maxLength: 4,
              decoration: const InputDecoration(labelText: "Digite a senha de 4 dígitos", labelStyle: TextStyle(color: Colors.blueAccent)),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c), child: const Text("Cancelar")),
            ElevatedButton(onPressed: () async {
              if (pC.text.length == 4) {
                _devicePassword = pC.text;
                _sendCommand("p${pC.text}");
                await _saveToDatabase(_displayName, pC.text);
                Navigator.pop(c);
              }
            }, child: const Text("Conectar")),
          ],
        )
    );
  }

  void _showSettings() {
    TextEditingController nC = TextEditingController(text: _displayName);
    TextEditingController pC = TextEditingController(text: _devicePassword);
    final formKey = GlobalKey<FormState>();

    showDialog(context: context, builder: (c) => AlertDialog(
      backgroundColor: const Color(0xFF222222),
      title: const Text("Configurar Dispositivo", style: TextStyle(color: Colors.white)),
      content: SingleChildScrollView(
        child: Form(
          key: formKey,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextFormField(
                controller: nC,
                maxLength: 15,
                decoration: const InputDecoration(labelText: "Novo Nome", labelStyle: TextStyle(color: Colors.blueAccent)),
                style: const TextStyle(color: Colors.white)
            ),
            TextFormField(
              controller: pC,
              maxLength: 4,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: "Nova Senha", labelStyle: TextStyle(color: Colors.blueAccent)),
              style: const TextStyle(color: Colors.white),
              validator: (v) => (v != null && v.isNotEmpty && v.length != 4) ? "A senha precisa de 4 dígitos" : null,
            ),
          ]),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: const Text("Cancelar")),
        ElevatedButton(onPressed: () async {
          if (formKey.currentState!.validate()) {
            String n = nC.text.isEmpty ? _displayName : nC.text;
            String p = pC.text.isEmpty ? _devicePassword : pC.text;
            if (pC.text.isNotEmpty) {
              _sendCommand("w$p");
              await _saveToDatabase(n, p);
              await Future.delayed(const Duration(milliseconds: 400));
            }
            if (nC.text.isNotEmpty) _sendCommand("n$n");
            if (mounted) Navigator.pop(c);
          }
        }, child: const Text("Salvar")),
      ],
    ));
  }

  void _showDeviceList() async {
    final prefs = await SharedPreferences.getInstance();
    List<String> list = prefs.getStringList('db_dimmers') ?? [];
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF111111),
      builder: (context) => Container(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text("Dispositivos Salvos", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            const Divider(color: Colors.white24),
            Expanded(
              child: ListView.builder(
                itemCount: list.length,
                itemBuilder: (context, i) {
                  var d = json.decode(list[i]);
                  return ListTile(
                    leading: const Icon(Icons.memory, color: Colors.blueAccent),
                    title: Text(d['name'], style: const TextStyle(color: Colors.white)),
                    subtitle: Text("ID: ${d['id']}", style: const TextStyle(color: Colors.grey)),
                    trailing: IconButton(icon: const Icon(Icons.delete, color: Colors.red), onPressed: () async {
                      list.removeAt(i);
                      await prefs.setStringList('db_dimmers', list);
                      Navigator.pop(context);
                    }),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  // --- CONSTRUÇÃO DO LAYOUT RESPONSIVO ---

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        elevation: 0,
        iconTheme: const IconThemeData(color: Colors.blueAccent),
        title: Text(_displayName, style: const TextStyle(color: Colors.blueAccent, letterSpacing: 1.5, fontWeight: FontWeight.bold, fontSize: 16)),
        actions: [
          IconButton(icon: const Icon(Icons.storage), onPressed: _showDeviceList),
          IconButton(icon: const Icon(Icons.settings), onPressed: _showSettings),
        ],
      ),
      body: OrientationBuilder(
        builder: (context, orientation) {
          bool isLandscape = orientation == Orientation.landscape;

          return SingleChildScrollView(
            child: Container(
              constraints: BoxConstraints(
                minHeight: MediaQuery.of(context).size.height - AppBar().preferredSize.height - MediaQuery.of(context).padding.top,
              ),
              padding: const EdgeInsets.symmetric(vertical: 20),
              alignment: Alignment.center,
              child: isLandscape
                  ? Row( // LAYOUT DEITADO
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _buildSlider(240), // Dial à esquerda
                  Column( // Itens à direita
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildStatusHeader(),
                      const SizedBox(height: 20),
                      _buildModeSelection(),
                      const SizedBox(height: 30),
                      _buildPowerButton(),
                    ],
                  ),
                ],
              )
                  : Column( // LAYOUT EM PÉ
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _buildStatusHeader(),
                  _buildSlider(280),
                  _buildModeSelection(),
                  _buildPowerButton(),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}