import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:palette_generator/palette_generator.dart';
import 'package:permission_handler/permission_handler.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeService();
  runApp(
    ChangeNotifierProvider(
      create: (_) => EqualizerProvider(),
      child: const KZSonicProApp(),
    ),
  );
}

Future<void> initializeService() async {
  final service = FlutterBackgroundService();
  const AndroidNotificationChannel channel = AndroidNotificationChannel(
    'kz_sonic_pro_channel',
    'KZ Sonic Pro Service',
    description: 'Motor de Audio de Alta Fidelidad',
    importance: Importance.low,
  );
  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin = FlutterLocalNotificationsPlugin();
  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(channel);

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      autoStart: true,
      isForegroundMode: true,
      notificationChannelId: 'kz_sonic_pro_channel',
      initialNotificationTitle: 'KZ Sonic Pro',
      initialNotificationContent: 'Listo',
      foregroundServiceNotificationId: 888,
    ),
    iosConfiguration: IosConfiguration(
      autoStart: true,
      onForeground: onStart,
      onBackground: onIosBackground,
    ),
  );
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  service.on('update').listen((event) {
    if (service is AndroidServiceInstance) {
      service.setForegroundNotificationInfo(
        title: "${event?['title'] ?? 'KZ Sonic Pro'}",
        content: "ENGINEER: ${event?['note'] ?? 'Calibrando...'}",
      );
    }
  });
  service.on('stopService').listen((event) {
    service.stopSelf();
  });
}

@pragma('vm:entry-point')
Future<bool> onIosBackground(ServiceInstance service) async {
  return true;
}

class AudioAnalysis {
  double lufs, rms, peak, centroid;
  Map<String, double> bandEnergy;
  String qualityWarning;
  List<String> recommendations;
  AudioAnalysis({required this.lufs, required this.rms, required this.peak, required this.centroid, required this.bandEnergy, required this.qualityWarning, required this.recommendations});
}

class AudioAnalyzer {
  static AudioAnalysis analyzeFFT(List<int> fftData) {
    Map<String, double> bandEnergy = {'31Hz': 0, '62Hz': 0, '125Hz': 0, '250Hz': 0, '500Hz': 0, '1kHz': 0, '2kHz': 0, '4kHz': 0, '8kHz': 0, '16kHz': 0};
    double totalEnergy = 0, weightedCentroid = 0;
    int bandIdx = 0;
    // Android FFT: index 0 is DC, index 1 is Nyquist. indices 2+ are real/imag pairs
    for (int i = 2; i < fftData.length - 1 && bandIdx < 10; i += 2) {
      double real = fftData[i].toDouble();
      double imag = fftData[i+1].toDouble();
      double magnitude = math.sqrt(real * real + imag * imag);
      
      double energy = magnitude / 128.0; // Normalize 0..1
      totalEnergy += energy;
      
      double freq = 31 * math.pow(2, bandIdx).toDouble();
      weightedCentroid += energy * freq;
      
      bandEnergy[bandEnergy.keys.elementAt(bandIdx)] = energy;
      if ((i + 2) % 6 == 0) bandIdx++; // Advance frequency bands
    }
    double centroid = totalEnergy > 0 ? weightedCentroid / totalEnergy : 2000.0;
    double lufs = (-40.0 + (totalEnergy * 5)).clamp(-70.0, -2.0);
    double peak = (bandEnergy.values.isEmpty ? 0.0 : bandEnergy.values.reduce((a, b) => a > b ? a : b) * 0.95).clamp(0.0, 1.0);
    double rms = math.sqrt(totalEnergy / 10);
    return AudioAnalysis(lufs: lufs, rms: rms, peak: peak, centroid: centroid, bandEnergy: bandEnergy, qualityWarning: lufs > -10.0 ? "⚠️ SEÑAL CALIENTE" : "Sistema estable.", recommendations: []);
  }

  static Map<String, double> recommendEQFromAnalysis(AudioAnalysis analysis, String genre) {
    Map<String, double> rec = {'31Hz': 0, '62Hz': 0, '125Hz': 0, '250Hz': 0, '500Hz': 0, '1kHz': 0, '2kHz': 0, '4kHz': 0, '8kHz': 0, '16kHz': 0};
    if (analysis.rms < 0.05) return rec;
    if (genre.contains("Rock")) rec['31Hz'] = 2.0;
    if (analysis.centroid < 1500) rec['4kHz'] = 2.5;
    return rec;
  }
}

class EqualizerProvider extends ChangeNotifier {
  static const _visualizerChannel = EventChannel('com.antigravity.kz_sonic_pro/visualizer');
  static const MethodChannel _audioChannel = MethodChannel('com.antigravity.kz_sonic_pro/audio');

  String currentTitle = "Esperando música...", currentArtist = "Artista Desconocido", currentGenre = "Default", selectedEarphone = 'KZ Sonic Pro', selectedConnection = 'Cabled (High-Res)', engineerNote = "Iniciando...";
  Uint8List? albumArtBytes;
  Color accentColor = const Color(0xFF00F2FF);
  String? _lastTrackKey;
  Map<String, double> bands = {'31Hz': 0.0, '62Hz': 0.0, '125Hz': 0.0, '250Hz': 0.0, '500Hz': 0.0, '1kHz': 0.0, '2kHz': 0.0, '4kHz': 0.0, '8kHz': 0.0, '16kHz': 0.0};
  bool isAiEnabled = true, isOutdoor = false, isMasterEnabled = true;
  List<int> fftData = List.filled(64, 0);
  double bassBoost = 40.0, virtualizer = 15.0, loudness = 100.0;
  AudioAnalysis? lastAnalysis;
  int minutesRemaining = 0, _historyIndex = -1;
  final List<Map<String, dynamic>> _history = [];
  final Map<String, String> _genreCache = {};
  Map<String, Map<String, double>> genreOffsets = {};
  Timer? _aiTimer, _masteringTimer, _sleepTimer;

  final Map<String, Map<String, dynamic>> earphonePresets = {
    'KZ Sonic Pro': {'bands': {'31Hz': 6.0, '62Hz': 4.5, '125Hz': 0.5, '250Hz': -3.0, '500Hz': -2.0, '1kHz': 1.5, '2kHz': 4.5, '4kHz': 7.5, '8kHz': 10.0, '16kHz': 12.0}, 'bass': 28.0},
    'KZ Saga': {'bands': {'31Hz': 4.5, '62Hz': 3.5, '125Hz': 0.0, '250Hz': -2.0, '500Hz': -1.0, '1kHz': 2.0, '2kHz': 3.5, '4kHz': 5.0, '8kHz': 6.5, '16kHz': 8.5}, 'bass': 22.0},
    'KZ ZSN Pro X': {'bands': {'31Hz': 7.0, '62Hz': 5.5, '125Hz': 1.0, '250Hz': -4.0, '500Hz': -2.5, '1kHz': 2.0, '2kHz': 5.0, '4kHz': 8.0, '8kHz': 11.0, '16kHz': 14.0}, 'bass': 32.0},
    'KZ ZS10 Pro': {'bands': {'31Hz': 5.0, '62Hz': 4.0, '125Hz': 1.5, '250Hz': 1.0, '500Hz': 3.0, '1kHz': 5.0, '2kHz': 6.5, '4kHz': 7.5, '8kHz': 9.0, '16kHz': 10.0}, 'bass': 20.0},
    'KZ PR2 (Planar)': {'bands': {'31Hz': 5.5, '62Hz': 5.0, '125Hz': 2.5, '250Hz': 2.0, '500Hz': 3.5, '1kHz': 5.5, '2kHz': 7.0, '4kHz': 9.0, '8kHz': 11.5, '16kHz': 15.0}, 'bass': 28.0},
    'KZ Castor Pro': {'bands': {'31Hz': 10.0, '62Hz': 8.0, '125Hz': 3.5, '250Hz': -1.5, '500Hz': -0.5, '1kHz': 1.5, '2kHz': 3.5, '4kHz': 5.5, '8kHz': 8.0, '16kHz': 10.0}, 'bass': 48.0},
    'KZ Castor (Bass)': {'bands': {'31Hz': 9.5, '62Hz': 7.0, '125Hz': 3.0, '250Hz': -2.0, '500Hz': -1.0, '1kHz': 1.0, '2kHz': 3.0, '4kHz': 5.0, '8kHz': 7.0, '16kHz': 9.0}, 'bass': 45.0},
    'Generic IEM': {'bands': {'31Hz': 1.5, '62Hz': 1.0, '125Hz': 0.0, '250Hz': 0.0, '500Hz': 0.0, '1kHz': 0.0, '2kHz': 1.0, '4kHz': 2.0, '8kHz': 3.0, '16kHz': 4.0}, 'bass': 8.0},
  };

  final Map<String, Map<String, dynamic>> connectionPresets = {
    'Cabled (High-Res)': {'loud': 100.0, 'virtual': 10.0},
    'KZ AZ09 Pro (BT)': {'loud': 400.0, 'virtual': 25.0},
    'KZ AZ15 (Perf BT)': {'loud': 500.0, 'virtual': 30.0},
    'KZ AE01 (Hook BT)': {'loud': 350.0, 'virtual': 20.0},
    'KZ VXS (TWS Engine)': {'loud': 350.0, 'virtual': 40.0},
    'Bluetooth (Generic)': {'loud': 250.0, 'virtual': 15.0},
  };

  final Map<String, Map<String, dynamic>> genrePresets = {
    'Rock': {
      'bands': {'31Hz': 10.0, '62Hz': 8.0, '125Hz': -2.0, '250Hz': -6.0, '500Hz': -8.0, '1kHz': -4.0, '2kHz': 3.0, '4kHz': 6.0, '8kHz': 9.0, '16kHz': 12.0},
      'bass': 20.0, 'virtual': 15.0, 'loud': 80.0
    },
    'Electronic': {
      'bands': {'31Hz': 12.0, '62Hz': 12.0, '125Hz': 4.0, '250Hz': 0.0, '500Hz': 0.0, '1kHz': 0.0, '2kHz': 2.0, '4kHz': 4.0, '8kHz': 8.0, '16kHz': 12.0},
      'bass': 45.0, 'virtual': 30.0, 'loud': 50.0
    },
    'Hip-Hop': {
      'bands': {'31Hz': 12.0, '62Hz': 10.0, '125Hz': 8.0, '250Hz': 4.0, '500Hz': 0.0, '1kHz': -2.0, '2kHz': -4.0, '4kHz': -2.0, '8kHz': 2.0, '16kHz': 5.0},
      'bass': 60.0, 'virtual': 5.0, 'loud': 100.0
    },
    'Regional': {
      'bands': {'31Hz': 4.0, '62Hz': 2.0, '125Hz': 1.0, '250Hz': 3.0, '500Hz': 6.0, '1kHz': 8.0, '2kHz': 10.0, '4kHz': 7.0, '8kHz': 4.0, '16kHz': 2.0},
      'bass': 25.0, 'virtual': 10.0, 'loud': 90.0
    },
    'Pop': {
      'bands': {'31Hz': 4.0, '62Hz': 2.0, '125Hz': 0.0, '250Hz': -2.0, '500Hz': 2.0, '1kHz': 5.0, '2kHz': 10.0, '4kHz': 12.0, '8kHz': 8.0, '16kHz': 6.0},
      'bass': 15.0, 'virtual': 20.0, 'loud': 70.0
    },
    'Latin': {
      'bands': {'31Hz': 8.0, '62Hz': 6.0, '125Hz': 2.0, '250Hz': 0.0, '500Hz': 2.0, '1kHz': 4.0, '2kHz': 6.0, '4kHz': 10.0, '8kHz': 12.0, '16kHz': 10.0},
      'bass': 35.0, 'virtual': 15.0, 'loud': 80.0
    },
    'Jazz': {
      'bands': {'31Hz': 2.0, '62Hz': 1.0, '125Hz': 4.0, '250Hz': 7.0, '500Hz': 10.0, '1kHz': 8.0, '2kHz': 6.0, '4kHz': 4.0, '8kHz': 0.0, '16kHz': -4.0},
      'bass': 5.0, 'virtual': 25.0, 'loud': 40.0
    },
    'Default': {
      'bands': {'31Hz': 0.0, '62Hz': 0.0, '125Hz': 0.0, '250Hz': 0.0, '500Hz': 0.0, '1kHz': 0.0, '2kHz': 0.0, '4kHz': 0.0, '8kHz': 0.0, '16kHz': 0.0},
      'bass': 10.0, 'virtual': 10.0, 'loud': 40.0
    },
  };

  EqualizerProvider() {
    _loadSettings();
    _visualizerChannel.receiveBroadcastStream().listen((data) {
      if (data is Uint8List) { 
        // Cast unsigned bytes to signed integers (-128 to 127) required for FFT math
        fftData = data.map((e) { int v = e.toInt(); return v > 127 ? v - 256 : v; }).toList(); 
        notifyListeners(); 
      }
    });
    
    // Escuchar cambios desde la notificación (Nativo -> Flutter)
    _audioChannel.setMethodCallHandler((call) async {
      if (call.method == "onStateChanged") {
        isMasterEnabled = call.arguments['enabled'] ?? true;
        notifyListeners();
      }
    });

    _startAiLoop();
  }

  void _startAiLoop() {
    _aiTimer?.cancel();
    _aiTimer = Timer.periodic(const Duration(seconds: 2), (t) {
      if (isAiEnabled && isMasterEnabled) { analyzeAudio(); if (lastAnalysis != null && lastAnalysis!.rms > 0.05) { recommendEQ(); autoNormalizeLoudness(); } }
    });
  }

  bool hasNotificationAccess = true;

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    
    // Verificar acceso a notificaciones nativo
    hasNotificationAccess = await const MethodChannel('com.antigravity.kz_sonic_pro/settings').invokeMethod('checkNotificationPermission');

    selectedEarphone = prefs.getString('selectedEarphone') ?? 'KZ Sonic Pro';
    selectedConnection = prefs.getString('selectedConnection') ?? 'Cabled (High-Res)';
    isMasterEnabled = prefs.getBool('isMasterEnabled') ?? true;
    isAiEnabled = prefs.getBool('isAiEnabled') ?? true;
    isOutdoor = prefs.getBool('isOutdoor') ?? false;
    bassBoost = prefs.getDouble('bassBoost') ?? 40.0;
    loudness = prefs.getDouble('loudness') ?? 100.0;
    virtualizer = prefs.getDouble('virtualizer') ?? 15.0;

    // Cargar ajustes personalizados por género
    String? offsetsJson = prefs.getString('genreOffsets');
    if (offsetsJson != null) {
      Map<String, dynamic> decoded = json.decode(offsetsJson);
      decoded.forEach((g, b) {
        genreOffsets[g] = Map<String, double>.from(b.map((key, value) => MapEntry(key, value.toDouble())));
      });
    }

    _applyTuning();
    notifyListeners();
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('selectedEarphone', selectedEarphone);
    await prefs.setString('selectedConnection', selectedConnection);
    await prefs.setBool('isMasterEnabled', isMasterEnabled);
    await prefs.setBool('isAiEnabled', isAiEnabled);
    await prefs.setBool('isOutdoor', isOutdoor);
    await prefs.setDouble('bassBoost', bassBoost);
    await prefs.setDouble('loudness', loudness);
    await prefs.setDouble('virtualizer', virtualizer);
    await prefs.setString('genreOffsets', json.encode(genreOffsets));
  }

  void _applyTuning() {
    final ear = earphonePresets[selectedEarphone]!;
    final conn = connectionPresets[selectedConnection]!;
    final genre = genrePresets[currentGenre] ?? genrePresets['Default']!;
    final offsets = genreOffsets[currentGenre] ?? {};
    
    engineerNote = isAiEnabled ? "IA: Calibrando para $currentGenre" : "Modo Manual";
    List<double> finalGains = [];
    double totalGainSum = 0.0;
    
    bands.forEach((k, v) {
      double e = (ear['bands'] as Map)[k] ?? 0.0;
      double g = (genre['bands'] as Map)[k] ?? 0.0;
      double off = offsets[k] ?? 0.0;
      
      double val = isAiEnabled ? (e + g + off) : v;
      val = val.clamp(-12.0, 12.0);
      if (isAiEnabled) bands[k] = val;
      
      finalGains.add(val);
      if (val > 0) totalGainSum += val; // Only positive peaks contribute to clipping
    });
    
    // Dynamic Pre-Gain Control to prevent clipping
    // If total EQ boost is high, we lower the baseline so the Limiter can breathe
    double preGainCorrection = totalGainSum > 15.0 ? -(totalGainSum * 0.3) : 0.0;
    
    for (int i = 0; i < finalGains.length; i++) {
        finalGains[i] = (finalGains[i] + preGainCorrection).clamp(-12.0, 12.0);
    }

    _audioChannel.invokeMethod('updateMastering', {
      'bands': finalGains,
      'bass': (genre['bass'] + ear['bass'] + bassBoost + (isOutdoor ? 25 : 0)).clamp(0.0, 100.0),
      'limiterGain': (conn['loud'] + loudness + (isOutdoor ? 500 : 0)).clamp(0.0, 2500.0),
      'virtualizer': (virtualizer + (isOutdoor ? 30 : 0)).clamp(0.0, 100.0),
    });
  }

  void updateMetadata(String title, String artist, String genre, {Uint8List? art}) async {
    String key = "${artist.trim()}_${title.trim()}".toLowerCase();
    if (key == _lastTrackKey && art == null) return;
    
    currentTitle = title; 
    currentArtist = artist; 
    albumArtBytes = art; 
    _lastTrackKey = key;

    // 1. Intentar obtener del caché
    if (_genreCache.containsKey(key)) {
      currentGenre = _genreCache[key]!;
    } else {
      // 2. Mapeo local inmediato
      currentGenre = _mapGenreToPreset(genre);
      
      // 3. Búsqueda profunda en la nube
      _detectGenreDynamic(title, artist).then((detected) {
        if (detected != "Default") {
          currentGenre = detected;
          _genreCache[key] = detected;
          _applyTuning();
          notifyListeners();
        }
      });
    }

    if (art != null) {
      final p = await PaletteGenerator.fromImageProvider(MemoryImage(art));
      accentColor = p.lightVibrantColor?.color ?? p.vibrantColor?.color ?? const Color(0xFF00F2FF);
    }
    
    _applyTuning(); 
    notifyListeners();
  }

  Future<String> _detectGenreDynamic(String title, String artist) async {
    try {
      final query = Uri.encodeComponent("$artist ${title.split('(')[0]}");
      final response = await http.get(Uri.parse("https://itunes.apple.com/search?term=$query&limit=1&entity=song")).timeout(const Duration(seconds: 3));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['resultCount'] > 0) return _mapGenreToPreset(data['results'][0]['primaryGenreName']);
      }
    } catch (_) {}
    return "Default";
  }

  String _mapGenreToPreset(String raw) {
    raw = raw.toLowerCase();
    if (raw.contains("rock") || raw.contains("metal") || raw.contains("grunge")) return "Rock";
    if (raw.contains("electronic") || raw.contains("dance") || raw.contains("techno") || raw.contains("house") || raw.contains("edm")) return "Electronic";
    if (raw.contains("hip") || raw.contains("rap") || raw.contains("trap") || raw.contains("r&b")) return "Hip-Hop";
    if (raw.contains("mexican") || raw.contains("regional") || raw.contains("banda") || raw.contains("norteño") || raw.contains("corridos")) return "Regional";
    if (raw.contains("pop") || raw.contains("indie")) return "Pop";
    if (raw.contains("latin") || raw.contains("reggaeton") || raw.contains("salsa") || raw.contains("bachata")) return "Latin";
    if (raw.contains("jazz") || raw.contains("blues") || raw.contains("classical")) return "Jazz";
    return "Default";
  }

  void setSelectedEarphone(String v) { selectedEarphone = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void setSelectedConnection(String v) { selectedConnection = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void setAiEnabled(bool v) { isAiEnabled = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void setOutdoor(bool v) { isOutdoor = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void toggleMaster(bool v) { isMasterEnabled = v; _audioChannel.invokeMethod('toggleEffects', {'enabled': v}); _saveSettings(); notifyListeners(); }
  void updateBand(String b, double v) { 
    if (isAiEnabled) {
      final ear = earphonePresets[selectedEarphone]!;
      final genre = genrePresets[currentGenre] ?? genrePresets['Default']!;
      double base = ((ear['bands'] as Map)[b] ?? 0.0) + ((genre['bands'] as Map)[b] ?? 0.0);
      genreOffsets.putIfAbsent(currentGenre, () => {})[b] = v - base;
      _saveSettings();
    }
    bands[b] = v; 
    _applyTuning(); 
    _recordHistory(); 
    notifyListeners(); 
  }
  void analyzeAudio() { lastAnalysis = AudioAnalyzer.analyzeFFT(fftData); }
  void recommendEQ() { if (lastAnalysis != null) { final rec = AudioAnalyzer.recommendEQFromAnalysis(lastAnalysis!, currentGenre); rec.forEach((k, v) => bands[k] = (bands[k]! * 0.7 + v * 0.3)); _applyTuning(); } }
  void autoNormalizeLoudness() { if (lastAnalysis != null) { loudness = (loudness + (-14.0 - lastAnalysis!.lufs) * 5).clamp(0.0, 100.0); _applyTuning(); } }
  void undo() { if (_historyIndex > 0) { _historyIndex--; bands = Map<String, double>.from(_history[_historyIndex]['bands']); _applyTuning(); notifyListeners(); } }
  void redo() { if (_historyIndex < _history.length - 1) { _historyIndex++; bands = Map<String, double>.from(_history[_historyIndex]['bands']); _applyTuning(); notifyListeners(); } }
  void _recordHistory() { while (_historyIndex < _history.length - 1) _history.removeLast(); _history.add({'bands': Map<String, double>.from(bands)}); _historyIndex = _history.length - 1; }
  void setSleepTimer(int m) { _sleepTimer?.cancel(); minutesRemaining = m; if (m > 0) { _sleepTimer = Timer.periodic(const Duration(minutes: 1), (t) { minutesRemaining--; if (minutesRemaining <= 0) { toggleMaster(false); t.cancel(); } notifyListeners(); }); } notifyListeners(); }
  void updateBass(double v) { bassBoost = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void updateVirtualizer(double v) { virtualizer = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void updateLoudness(double v) { loudness = v; _applyTuning(); _saveSettings(); notifyListeners(); }
}

class KZSonicProApp extends StatelessWidget {
  const KZSonicProApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(debugShowCheckedModeBanner: false, theme: ThemeData.dark().copyWith(scaffoldBackgroundColor: const Color(0xFF0A0A0C), textTheme: GoogleFonts.outfitTextTheme(ThemeData.dark().textTheme)), home: const MainScreen());
  }
}

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});
  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  static const EventChannel _metadataChannel = EventChannel('com.antigravity.kz_sonic_pro/music_metadata');
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initApp();
    _metadataChannel.receiveBroadcastStream().listen((data) {
      if (mounted && data != null) context.read<EqualizerProvider>().updateMetadata(data['title'] ?? "Sin Título", data['artist'] ?? "Desconocido", data['genre'] ?? "", art: data['artBytes']);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      context.read<EqualizerProvider>()._loadSettings();
    }
  }

  Future<void> _initApp() async {
    await _requestPermissions();
    const MethodChannel('com.antigravity.kz_sonic_pro/audio').invokeMethod('initEffects', {'sessionId': 0});
  }

  Future<void> _requestPermissions() async {
    // Lista completa de permisos críticos
    Map<Permission, PermissionStatus> statuses = await [
      Permission.notification,
      Permission.microphone,
      if (Platform.isAndroid) Permission.audio, // Android 13+
      if (Platform.isAndroid) Permission.storage, // Older Android
    ].request();
    
    // Optimización de batería (Infinix-Specific)
    if (await Permission.ignoreBatteryOptimizations.isDenied) {
      await Permission.ignoreBatteryOptimizations.request();
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<EqualizerProvider>();
    return Scaffold(
      body: Stack(children: [
        AnimatedContainer(duration: const Duration(seconds: 2), decoration: BoxDecoration(gradient: RadialGradient(center: Alignment.topLeft, radius: 1.5, colors: [p.accentColor.withOpacity(0.15), const Color(0xFF0A0A0C)]))),
        SafeArea(child: CustomScrollView(slivers: [
          SliverAppBar(
            floating: true, 
            backgroundColor: Colors.transparent, 
            elevation: 0, 
            leading: Padding(
              padding: const EdgeInsets.all(8.0),
              child: Image.file(
                File('C:\\Users\\gadiel.palma\\.gemini\\antigravity\\brain\\cf0a5bc4-c623-4ea5-9ff1-7c8bf4d8a4ea\\kz_minimalist_logo_1778279278722.png'),
                errorBuilder: (_, __, ___) => Icon(Icons.blur_on, color: p.accentColor),
              ),
            ),
            titleSpacing: 0,
            title: const Text('KZ SONIC PRO', style: TextStyle(fontSize: 14, letterSpacing: 3, fontWeight: FontWeight.bold)), 
            actions: [if (p.minutesRemaining > 0) Center(child: Text('${p.minutesRemaining}m ', style: const TextStyle(color: Colors.orange, fontWeight: FontWeight.bold))), const SizedBox(width: 10)]
          ),
          SliverToBoxAdapter(child: Padding(padding: const EdgeInsets.all(20), child: Column(children: [
            _buildNowPlaying(p), const SizedBox(height: 30), _buildVisualizer(p), const SizedBox(height: 30), _buildDashboard(p), const SizedBox(height: 30), _buildEQ(p), const SizedBox(height: 100),
          ])))
        ])),
        _buildBottom(p),
        // Botón de Comparación A/B (Master Bypass)
        Positioned(
          right: 20,
          bottom: 120,
          child: GestureDetector(
            onLongPressStart: (_) => p.toggleMaster(false),
            onLongPressEnd: (_) => p.toggleMaster(true),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.orange.withOpacity(0.2),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.orange.withOpacity(0.5), width: 2),
                boxShadow: [BoxShadow(color: Colors.orange.withOpacity(0.1), blurRadius: 10)]
              ),
              child: const Column(
                children: [
                  Icon(Icons.compare_arrows, color: Colors.orange, size: 20),
                  Text("A/B", style: TextStyle(color: Colors.orange, fontSize: 8, fontWeight: FontWeight.bold)),
                ],
              ),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _buildVisualizer(EqualizerProvider p) => Container(height: 120, width: double.infinity, decoration: BoxDecoration(color: Colors.white.withOpacity(0.03), borderRadius: BorderRadius.circular(24), border: Border.all(color: p.accentColor.withOpacity(0.1))), child: ClipRRect(borderRadius: BorderRadius.circular(24), child: CustomPaint(painter: ProVisualizerPainter(fftData: p.fftData, color: p.accentColor, isAiActive: p.isAiEnabled))));

  Widget _buildNowPlaying(EqualizerProvider p) => Column(children: [
    Container(width: 220, height: 220, decoration: BoxDecoration(borderRadius: BorderRadius.circular(40), image: p.albumArtBytes != null ? DecorationImage(image: MemoryImage(p.albumArtBytes!), fit: BoxFit.cover) : null, boxShadow: [BoxShadow(color: p.accentColor.withOpacity(0.4), blurRadius: 40, spreadRadius: -5)]), child: p.albumArtBytes == null ? const Icon(Icons.music_note, color: Colors.white24, size: 80) : null),
    const SizedBox(height: 25),
    Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Text(p.currentTitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold, letterSpacing: -1)), 
        if (!p.hasNotificationAccess || p.currentTitle == "Esperando música...") 
          TextButton.icon(
            onPressed: () => const MethodChannel('com.antigravity.kz_sonic_pro/settings').invokeMethod('openNotificationSettings'),
            icon: const Icon(Icons.settings, color: Colors.orange, size: 16),
            label: const Text("Habilitar Detección de Música", style: TextStyle(color: Colors.orange, fontSize: 12)),
          )
        else
          Text(p.currentArtist, maxLines: 1, style: TextStyle(color: Colors.white54, fontSize: 16)),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(color: p.accentColor.withOpacity(0.1), borderRadius: BorderRadius.circular(10), border: Border.all(color: p.accentColor.withOpacity(0.2))),
          child: Text(p.currentGenre.toUpperCase(), style: TextStyle(color: p.accentColor, fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 1.5)),
        ),
      ])),
      const SizedBox(width: 10),
      _buildToggle(p),
    ]),
  ]);

  Widget _buildToggle(EqualizerProvider p) => GestureDetector(onTap: () => p.toggleMaster(!p.isMasterEnabled), child: AnimatedContainer(duration: const Duration(milliseconds: 300), padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: p.isMasterEnabled ? p.accentColor : Colors.white10, shape: BoxShape.circle, boxShadow: p.isMasterEnabled ? [BoxShadow(color: p.accentColor.withOpacity(0.5), blurRadius: 15)] : []), child: Icon(Icons.power_settings_new, color: p.isMasterEnabled ? Colors.black : Colors.white24, size: 24)));

  Widget _buildDashboard(EqualizerProvider p) => Container(padding: const EdgeInsets.all(20), decoration: BoxDecoration(color: p.accentColor.withOpacity(0.05), borderRadius: BorderRadius.circular(24), border: Border.all(color: p.accentColor.withOpacity(0.2))), child: Column(children: [
    Row(children: [Icon(Icons.auto_awesome, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('INGENIERO IA', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.isAiEnabled, onChanged: (v) => p.setAiEnabled(v), activeColor: p.accentColor)]),
    const SizedBox(height: 10),
    Row(children: [Icon(Icons.park, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('MODO EXTERIOR', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.isOutdoor, onChanged: (v) => p.setOutdoor(v), activeColor: p.accentColor)]),
    const SizedBox(height: 15), Text(p.engineerNote, style: const TextStyle(fontSize: 12, color: Colors.white70)),
    const SizedBox(height: 20), _buildSelectors(p),
  ]));

  Widget _buildSelectors(EqualizerProvider p) => Column(children: [
    _buildDrop('Hardware', p.selectedEarphone, p.earphonePresets.keys.toList(), (v) => p.setSelectedEarphone(v!), Icons.headset),
    const SizedBox(height: 12), _buildDrop('Módulo', p.selectedConnection, p.connectionPresets.keys.toList(), (v) => p.setSelectedConnection(v!), Icons.bluetooth_audio),
  ]);

  Widget _buildDrop(String label, String value, List<String> items, Function(String?) onChanged, IconData icon) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Text(label, style: const TextStyle(fontSize: 9, color: Colors.grey)), const SizedBox(height: 4),
    Container(padding: const EdgeInsets.symmetric(horizontal: 12), decoration: BoxDecoration(color: Colors.black26, borderRadius: BorderRadius.circular(12)), child: DropdownButtonHideUnderline(child: DropdownButton<String>(value: value, isExpanded: true, dropdownColor: const Color(0xFF1A1A1C), icon: Icon(icon, size: 16), items: items.map((s) => DropdownMenuItem(value: s, child: Text(s, style: const TextStyle(fontSize: 12)))).toList(), onChanged: onChanged))),
  ]);

  Widget _buildEQ(EqualizerProvider p) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
      const Text('PRECISION EQUALIZER', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
      IconButton(icon: const Icon(Icons.refresh, size: 16, color: Colors.grey), onPressed: () { p.bands.updateAll((k, v) => 0.0); p._applyTuning(); p._saveSettings(); p.notifyListeners(); }, tooltip: "Reset EQ"),
    ]),
    const SizedBox(height: 20),
    SizedBox(height: 150, child: Row(children: p.bands.keys.map((b) => Expanded(child: Column(children: [Expanded(child: RotatedBox(quarterTurns: 3, child: Slider(min: -12, max: 12, value: p.bands[b]!, onChanged: (v) => p.updateBand(b, v), activeColor: p.accentColor))), Text(b.replaceAll('Hz', ''), style: const TextStyle(fontSize: 8, color: Colors.grey))]))).toList())),
    const SizedBox(height: 30),
    const Text('MASTERING ENGINES', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const SizedBox(height: 10),
    _buildMasteringSlider(p, 'BASS ENHANCEMENT', p.bassBoost, 0, 100, (v) => p.updateBass(v)),
    _buildMasteringSlider(p, 'SPATIAL VIRTUALIZER', p.virtualizer, 0, 100, (v) => p.updateVirtualizer(v)),
    _buildMasteringSlider(p, 'LOUDNESS NORMALIZER', p.loudness, 0, 200, (v) => p.updateLoudness(v)),
  ]);

  Widget _buildMasteringSlider(EqualizerProvider p, String label, double value, double min, double max, Function(double) onChanged) => Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [Text(label, style: const TextStyle(fontSize: 10, color: Colors.grey)), Text('${value.toInt()}%', style: TextStyle(fontSize: 10, color: p.accentColor, fontWeight: FontWeight.bold))]),
    SliderTheme(data: SliderTheme.of(context).copyWith(trackHeight: 2, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6)), child: Slider(min: min, max: max, value: value, onChanged: onChanged, activeColor: p.accentColor, inactiveColor: Colors.white10)),
  ]));

  Widget _buildBottom(EqualizerProvider p) => Positioned(bottom: 0, left: 0, right: 0, child: Container(height: 80, decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, Colors.black])), padding: const EdgeInsets.symmetric(horizontal: 20), child: Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [IconButton(icon: const Icon(Icons.undo), onPressed: p.undo), IconButton(icon: const Icon(Icons.redo), onPressed: p.redo), IconButton(icon: const Icon(Icons.timer), onPressed: () => _showSleepTimer(p))])));

  void _showSleepTimer(EqualizerProvider p) {
    showModalBottomSheet(context: context, backgroundColor: const Color(0xFF1A1A1C), shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))), builder: (c) => Padding(padding: const EdgeInsets.all(20), child: Column(mainAxisSize: MainAxisSize.min, children: [
      const Text('TEMPORIZADOR DE APAGADO', style: TextStyle(fontWeight: FontWeight.bold)), const SizedBox(height: 20),
      Wrap(spacing: 10, children: [15, 30, 45, 60].map((m) => ActionChip(label: Text('$m min'), onPressed: () { p.setSleepTimer(m); Navigator.pop(context); })).toList()),
      const SizedBox(height: 10), ActionChip(label: const Text('CANCELAR'), onPressed: () { p.setSleepTimer(0); Navigator.pop(context); })
    ])));
  }
}

class ProVisualizerPainter extends CustomPainter {
  final List<int> fftData;
  final Color color;
  final bool isAiActive;

  ProVisualizerPainter({required this.fftData, required this.color, required this.isAiActive});

  @override
  void paint(Canvas canvas, Size size) {
    if (fftData.isEmpty) return;

    final barCount = 32;
    final spacing = 4.0;
    final totalSpacing = spacing * (barCount - 1);
    final barWidth = (size.width - totalSpacing) / barCount;

    final paint = Paint()
      ..style = PaintingStyle.fill;

    for (int i = 0; i < barCount; i++) {
      // Tomamos una muestra del FFT para cada barra
      int dataIdx = (i * (fftData.length / 2) / barCount).floor();
      // fftData en Dart ya es Int8 después del parseo. Usamos el valor absoluto para graficar la magnitud.
      double magnitude = fftData[dataIdx].abs().toDouble() * (size.height / 128);
      
      // Altura mínima para que siempre se vea algo de actividad
      double height = (magnitude * 1.5).clamp(4.0, size.height);
      
      double x = i * (barWidth + spacing);
      double y = size.height - height;

      // Degradado para cada barra
      paint.shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          color,
          color.withOpacity(0.3),
          color.withOpacity(0.05),
        ],
      ).createShader(Rect.fromLTWH(x, y, barWidth, height));

      // Dibujar barra con bordes redondeados arriba
      canvas.drawRRect(
        RRect.fromRectAndCorners(
          Rect.fromLTWH(x, y, barWidth, height),
          topLeft: const Radius.circular(10),
          topRight: const Radius.circular(10),
          bottomLeft: const Radius.circular(2),
          bottomRight: const Radius.circular(2),
        ),
        paint,
      );

      // Resplandor en la punta de la barra
      canvas.drawCircle(
        Offset(x + barWidth / 2, y),
        2.0,
        Paint()..color = color..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => true;
}
