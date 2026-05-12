import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:palette_generator/palette_generator.dart';
import 'package:just_audio/just_audio.dart';
import 'package:audio_session/audio_session.dart';
import 'package:file_picker/file_picker.dart';
import 'dart:io';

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
      initialNotificationTitle: 'KZ Sonic Pro: Calibrando...',
      initialNotificationContent: 'Ingeniero de Bolsillo Activo',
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
  // Comunicación con la UI
  service.on('update').listen((event) {
    if (service is AndroidServiceInstance) {
      service.setForegroundNotificationInfo(
        title: "${event?['title'] ?? 'KZ Sonic Pro'}",
        content: "ENGINEER: ${event?['note'] ?? 'Calibrando audio...'}",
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

class EqualizerProvider extends ChangeNotifier {
  static const _metadataChannel = EventChannel('com.antigravity.kz_sonic_pro/music_metadata');
  static const _visualizerChannel = EventChannel('com.antigravity.kz_sonic_pro/visualizer');
  static const MethodChannel _audioChannel = MethodChannel('com.antigravity.kz_sonic_pro/audio');

  String currentTitle = "Esperando música...";
  String currentArtist = "Artista Desconocido";
  String currentGenre = "Default";
  String selectedModel = "KZ Saga";
  Uint8List? albumArtBytes;
  Color accentColor = const Color(0xFF00F2FF);
  bool isAiEnabled = true;
  bool isOutdoor = false;
  List<int> fftData = List.filled(64, 0);
  double bassBoost = 75.0;
  double virtualizer = 60.0;
  double loudness = 30.0;
  String engineerNote = "Iniciando calibración del sistema...";
  bool isMasterEnabled = true;
  
  Timer? _sleepTimer;
  int minutesRemaining = 0;
  
  // Memoria de Sesión para evitar parpadeos de género
  final Map<String, String> _genreCache = {};
  String _lastTrackKey = "";

  Map<String, double> bands = {
    '31Hz': 0.0, '62Hz': 0.0, '125Hz': 0.0, '250Hz': 0.0, '500Hz': 0.0,
    '1kHz': 0.0, '2kHz': 0.0, '4kHz': 0.0, '8kHz': 0.0, '16kHz': 0.0,
  };

  final Map<String, Map<String, dynamic>> modelPresets = {
    'KZ Saga': {
      'bands': {'31Hz': 1.5, '62Hz': 1.0, '125Hz': -1.0, '250Hz': -2.5, '500Hz': -1.0, '1kHz': 0.0, '2kHz': 1.5, '4kHz': 2.5, '8kHz': 3.5, '16kHz': 5.5},
      'bass': 15.0, 'virtual': 10.0, 'loud': 30.0
    },
    'KZ Sonic Pro': {
      'bands': {'31Hz': 2.0, '62Hz': 1.0, '125Hz': 0.0, '250Hz': -1.5, '500Hz': -0.5, '1kHz': 0.5, '2kHz': 1.5, '4kHz': 2.5, '8kHz': 4.0, '16kHz': 6.0},
      'bass': 20.0, 'virtual': 20.0, 'loud': 40.0
    },
    'KZ Castor Pro': {
      'bands': {'31Hz': 2.5, '62Hz': 1.5, '125Hz': 0.5, '250Hz': -3.5, '500Hz': -2.0, '1kHz': 0.5, '2kHz': 2.0, '4kHz': 3.5, '8kHz': 4.5, '16kHz': 7.0},
      'bass': 20.0, 'virtual': 15.0, 'loud': 40.0
    },
    'Sony WH-XM5': {
      'bands': {'31Hz': -2.0, '62Hz': -1.5, '125Hz': -1.0, '250Hz': -0.5, '500Hz': 1.0, '1kHz': 1.5, '2kHz': 2.0, '4kHz': 3.0, '8kHz': 4.0, '16kHz': 5.0},
      'bass': 15.0, 'virtual': 20.0, 'loud': 30.0
    },
    'AirPods Pro': {
      'bands': {'31Hz': 4.0, '62Hz': 3.0, '125Hz': 1.5, '250Hz': 0.5, '500Hz': -0.5, '1kHz': 0.0, '2kHz': 1.5, '4kHz': 2.5, '8kHz': 3.5, '16kHz': 4.0},
      'bass': 20.0, 'virtual': 20.0, 'loud': 25.0
    },
    'Sennheiser HD': {
      'bands': {'31Hz': 5.0, '62Hz': 4.0, '125Hz': 2.0, '250Hz': 0.5, '500Hz': 0.0, '1kHz': 0.5, '2kHz': 1.0, '4kHz': 2.0, '8kHz': 3.0, '16kHz': 6.0},
      'bass': 15.0, 'virtual': 25.0, 'loud': 20.0
    },
    'Infinix Master': {
      'bands': {'31Hz': 1.5, '62Hz': 1.0, '125Hz': 0.0, '250Hz': -1.0, '500Hz': 0.0, '1kHz': 1.0, '2kHz': 2.0, '4kHz': 3.0, '8kHz': 4.0, '16kHz': 7.0},
      'bass': 10.0, 'virtual': 15.0, 'loud': 60.0
    },
  };

  final Map<String, Map<String, dynamic>> genrePresets = {
    'Rock': {
      'bands': <String, double>{'31Hz': 1.0, '62Hz': 0.5, '125Hz': -1.0, '250Hz': -3.0, '500Hz': -1.5, '1kHz': -0.5, '2kHz': 1.0, '4kHz': 2.0, '8kHz': 2.5, '16kHz': 4.0},
      'bass': 8.0, 'virtual': 5.0, 'loud': 60.0
    },
    'Electronic': {
      'bands': <String, double>{'31Hz': 2.5, '62Hz': 1.5, '125Hz': 0.5, '250Hz': -4.0, '500Hz': -3.0, '1kHz': -1.0, '2kHz': 1.0, '4kHz': 2.0, '8kHz': 3.0, '16kHz': 5.0},
      'bass': 10.0, 'virtual': 8.0, 'loud': 50.0
    },
    'Hip-Hop': {
      'bands': <String, double>{'31Hz': 3.0, '62Hz': 2.0, '125Hz': 0.5, '250Hz': -2.5, '500Hz': -1.0, '1kHz': 0.5, '2kHz': 1.5, '4kHz': 2.0, '8kHz': 2.5, '16kHz': 3.0},
      'bass': 15.0, 'virtual': 5.0, 'loud': 70.0
    },
    'Pop': {
      'bands': <String, double>{'31Hz': 0.5, '62Hz': 0.5, '125Hz': -1.0, '250Hz': -2.5, '500Hz': -1.0, '1kHz': 0.5, '2kHz': 1.5, '4kHz': 2.5, '8kHz': 3.0, '16kHz': 4.5},
      'bass': 5.0, 'virtual': 5.0, 'loud': 40.0
    },
    'Jazz': {
      'bands': <String, double>{'31Hz': 0.0, '62Hz': 0.0, '125Hz': -2.0, '250Hz': -1.5, '500Hz': 0.5, '1kHz': 1.0, '2kHz': 1.5, '4kHz': 2.0, '8kHz': 2.5, '16kHz': 3.5},
      'bass': 0.0, 'virtual': 10.0, 'loud': 50.0
    },
    'Classical': {
      'bands': <String, double>{'31Hz': 3.0, '62Hz': 2.0, '125Hz': 1.0, '250Hz': 0.0, '500Hz': 0.0, '1kHz': 1.0, '2kHz': 2.0, '4kHz': 3.0, '8kHz': 4.0, '16kHz': 6.0},
      'bass': 5.0, 'virtual': 5.0, 'loud': 45.0
    },
    'Regional': {
      'bands': <String, double>{'31Hz': 3.5, '62Hz': 2.5, '125Hz': 1.0, '250Hz': -3.5, '500Hz': -2.0, '1kHz': 1.0, '2kHz': 2.0, '4kHz': 3.0, '8kHz': 4.0, '16kHz': 6.5},
      'bass': 12.0, 'virtual': 5.0, 'loud': 70.0
    },
    'Default': {
      'bands': <String, double>{'31Hz': 1.0, '62Hz': 1.0, '125Hz': 0.0, '250Hz': -1.5, '500Hz': 0.0, '1kHz': 1.0, '2kHz': 1.5, '4kHz': 2.0, '8kHz': 2.5, '16kHz': 3.5},
      'bass': 10.0, 'virtual': 10.0, 'loud': 25.0
    },
  };

  EqualizerProvider() {
    _loadSettings();
    _loadCustomPresets();
    _visualizerChannel.receiveBroadcastStream().listen((data) {
      if (data is Uint8List) {
        _processFft(data);
      }
    });
  }

  // Presets customizados del usuario
  final Map<String, Map<String, dynamic>> customPresets = {};

  Future<void> _loadCustomPresets() async {
    final prefs = await SharedPreferences.getInstance();
    final presetsJson = prefs.getString('customPresets') ?? '{}';
    try {
      final decoded = json.decode(presetsJson) as Map<String, dynamic>;
      decoded.forEach((name, preset) {
        customPresets[name] = Map<String, dynamic>.from(preset as Map<String, dynamic>);
      });
      notifyListeners();
    } catch (e) {
      debugPrint('Error loading custom presets: $e');
    }
  }

  Future<void> saveCustomPreset(String name) async {
    if (name.isEmpty) return;
    customPresets[name] = {
      'bands': Map<String, double>.from(bands),
      'bassBoost': bassBoost,
      'virtualizer': virtualizer,
      'loudness': loudness,
      'genre': currentGenre,
    };
    await _savePresetsToStorage();
    notifyListeners();
  }

  Future<void> loadCustomPreset(String name) async {
    if (!customPresets.containsKey(name)) return;
    final preset = customPresets[name]!;
    bands = Map<String, double>.from(preset['bands'] as Map<String, dynamic>);
    bassBoost = preset['bassBoost'] as double? ?? 75.0;
    virtualizer = preset['virtualizer'] as double? ?? 60.0;
    loudness = preset['loudness'] as double? ?? 30.0;
    _applyTuning();
    notifyListeners();
  }

  Future<void> deleteCustomPreset(String name) async {
    customPresets.remove(name);
    await _savePresetsToStorage();
    notifyListeners();
  }

  Future<void> _savePresetsToStorage() async {
    final prefs = await SharedPreferences.getInstance();
    final presetsJson = json.encode(customPresets);
    await prefs.setString('customPresets', presetsJson);
  }

  String exportPresetsAsJson() {
    return json.encode(customPresets);
  }

  Future<void> importPresetsFromJson(String jsonStr) async {
    try {
      final decoded = json.decode(jsonStr) as Map<String, dynamic>;
      decoded.forEach((name, preset) {
        customPresets[name] = Map<String, dynamic>.from(preset as Map<String, dynamic>);
      });
      await _savePresetsToStorage();
      notifyListeners();
    } catch (e) {
      debugPrint('Error importing presets: $e');
    }
  }

  void _processFft(Uint8List raw) {
    // Procesar FFT para obtener magnitudes legibles para el visualizer
    List<int> magnitudes = [];
    for (int i = 0; i < 64; i++) {
      int r = raw[i * 2];
      int im = raw[i * 2 + 1];
      double mag = (r * r + im * im).toDouble();
      magnitudes.add(mag.toInt().clamp(0, 100));
    }
    fftData = magnitudes;
    notifyListeners();
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    selectedModel = prefs.getString('selectedModel') ?? 'KZ Saga';
    isAiEnabled = prefs.getBool('isAiEnabled') ?? true;
    isMasterEnabled = prefs.getBool('isMasterEnabled') ?? true;
    bassBoost = prefs.getDouble('bassBoost') ?? 75.0;
    virtualizer = prefs.getDouble('virtualizer') ?? 60.0;
    loudness = prefs.getDouble('loudness') ?? 30.0;
    _applyTuning();
    notifyListeners();
  }

  Future<void> _saveSetting(String key, dynamic value) async {
    final prefs = await SharedPreferences.getInstance();
    if (value is String) await prefs.setString(key, value);
    if (value is bool) await prefs.setBool(key, value);
    if (value is double) await prefs.setDouble(key, value);
  }

  void setModel(String model) {
    selectedModel = model;
    _saveSetting('selectedModel', model);
    _applyTuning();
    notifyListeners();
  }

  void setOutdoor(bool val) {
    isOutdoor = val;
    _applyTuning();
    notifyListeners();
  }

  void _applyTuning() {
    if (!isAiEnabled) return;
    
    final modelPreset = modelPresets[selectedModel]!;
    final basePreset = genrePresets[currentGenre] ?? genrePresets['Default']!;

    _updateEngineerNote();

    double finalBass = (basePreset['bass'] as double) + (modelPreset['bass'] as double);
    double finalVirtual = (basePreset['virtual'] as double) + (modelPreset['virtual'] as double);
    
    double outdoorBassAdj = 0;
    double outdoorLoudAdj = 0;
    double outdoorMidAdj = 0;

    if (isOutdoor) {
      outdoorBassAdj = 15; // Pegada seria
      finalVirtual += 10;  // Más espacio
      outdoorLoudAdj = 200; // Más volumen limpio
      outdoorMidAdj = 3.0;  // Brillo para cortar el ruido
    }

    // Aplicar límites estrictos de fidelidad
    finalBass = (finalBass + outdoorBassAdj).clamp(0.0, 30.0);
    finalVirtual = finalVirtual.clamp(0.0, 20.0);

    // 0. Inteligencia de Mood (Basada en Título)
    String titleLow = currentTitle.toLowerCase();
    double moodBassAdj = 0;
    double moodVirtualAdj = 0;
    double moodAirAdj = 0;

    if (titleLow.contains("acoustic") || titleLow.contains("unplugged") || titleLow.contains("piano")) {
      moodBassAdj = -10.0; 
      moodAirAdj = 2.0;   
    } else if (titleLow.contains("live") || titleLow.contains("concert") || titleLow.contains("en vivo")) {
      moodVirtualAdj = 15.0; 
    } else if (titleLow.contains("remix") || titleLow.contains("club") || titleLow.contains("dance")) {
      moodBassAdj = 10.0;    
    }

    final modelBands = (modelPreset['bands'] as Map).map((k, v) => MapEntry(k.toString(), (v as num).toDouble()));
    final genreBands = (basePreset['bands'] as Map).map((k, v) => MapEntry(k.toString(), (v as num).toDouble()));

    // 1. Calcular Ganancias de Bandas (Ecualización de 10 Bandas)
    List<double> bandGains = [];
    int i = 0;
    bands.keys.forEach((key) {
      double b = modelBands[key] ?? 0.0;
      double g = genreBands[key] ?? 0.0;
      
      // Inteligencia de Ajuste
      double airAdj = (i == 9) ? moodAirAdj : 0; // 16kHz
      double presenceAdj = (i == 7) ? outdoorMidAdj : 0; // 4kHz
      
      double total = b + g + airAdj + presenceAdj;
      bands[key] = total;
      bandGains.add(total);
      i++;
    });

    // 2. Calcular Compensación de Ganancia (AGC)
    double totalBandsValue = 0;
    bands.forEach((k, v) => totalBandsValue += v);
    double agcCompensator = (totalBandsValue < 0) ? (totalBandsValue.abs() * 35) : 40;
    double finalLoud = (basePreset['loud'] as double) + (modelPreset['loud'] as double) + agcCompensator;

    // 3. Enviar al motor DynamicsProcessing (Nativo)
    _audioChannel.invokeMethod('updateMastering', {
      'bands': bandGains,
      'bass': (finalBass + moodBassAdj).clamp(0.0, 30.0),
      'limiterGain': (finalLoud + outdoorLoudAdj).clamp(0.0, 1500.0)
    });

    // 4. Efectos secundarios sutiles (Capado a 15 para nitidez absoluta)
    _audioChannel.invokeMethod('setVirtualizer', {
      'value': (finalVirtual + moodVirtualAdj).clamp(0.0, 15.0).toInt()
    });

    notifyListeners();

    // Enviar actualización al servicio de fondo para la notificación pro
    try {
      FlutterBackgroundService().invoke('update', {
        'title': currentTitle,
        'genre': currentGenre,
        'note': engineerNote,
      });
    } catch (e) {}
  }

  void updateMetadata(String title, String artist, String genre, {Uint8List? art}) async {
    String trackKey = "${artist.trim()}_${title.trim()}".toLowerCase();
    
    // Si es la misma canción y ya tenemos un género en caché, no hacer nada
    if (trackKey == _lastTrackKey && _genreCache.containsKey(trackKey)) {
      if (art != null) albumArtBytes = art;
      notifyListeners();
      return;
    }

    currentTitle = title;
    currentArtist = artist;
    albumArtBytes = art;
    _lastTrackKey = trackKey;

    // 1. Intentar recuperar de caché local
    if (_genreCache.containsKey(trackKey)) {
      currentGenre = _genreCache[trackKey]!;
    } else {
      // 2. Si no hay caché, usar el género del reproductor como base temporal
      currentGenre = _mapGenreToPreset(genre);
      
      // 3. Iniciar búsqueda profunda (Async)
      _detectGenreDynamic(title, artist).then((detected) {
        if (detected != "Pop" || currentGenre == "Pop") {
          currentGenre = detected;
          _genreCache[trackKey] = detected;
          _applyTuning();
          notifyListeners();
        }
      });
    }
    
    if (art != null) {
      final palette = await PaletteGenerator.fromImageProvider(MemoryImage(art));
      accentColor = palette.dominantColor?.color ?? const Color(0xFF00F2FF);
    }
    
    _applyTuning();
    notifyListeners();
  }

  String _mapGenreToPreset(String raw) {
    raw = raw.toLowerCase();
    
    // ROCK & ALTERNATIVE
    if (raw.contains("rock") || raw.contains("metal") || raw.contains("punk") || 
        raw.contains("grunge") || raw.contains("alternative") || raw.contains("indie") || 
        raw.contains("progressive")) return "Rock";
    
    // HIP-HOP & URBAN
    if (raw.contains("hip") || raw.contains("rap") || raw.contains("trap") || 
        raw.contains("urban") || raw.contains("reggaeton") || raw.contains("dembow") || 
        raw.contains("r&b")) return "Hip-Hop";
    
    // REGIONAL & LATIN
    if (raw.contains("mexicana") || raw.contains("regional") || raw.contains("corridos") || 
        raw.contains("banda") || raw.contains("mariachi") || raw.contains("norteño") || 
        raw.contains("sierreño") || raw.contains("grupero")) return "Regional";
    
    if (raw.contains("salsa") || raw.contains("bachata") || raw.contains("merengue") || 
        raw.contains("cumbia") || raw.contains("latino") || raw.contains("vallenato")) return "Regional";
    
    // ELECTRONIC
    if (raw.contains("electronic") || raw.contains("dance") || raw.contains("house") || 
        raw.contains("techno") || raw.contains("edm") || raw.contains("trance") || 
        raw.contains("dubstep") || raw.contains("synth")) return "Electronic";
    
    // JAZZ & BLUES
    if (raw.contains("jazz") || raw.contains("blues") || raw.contains("soul") || 
        raw.contains("funk") || raw.contains("gospel")) return "Jazz";
    
    // CLASSICAL
    if (raw.contains("classical") || raw.contains("symphony") || raw.contains("orchestra") || 
        raw.contains("instrumental") || raw.contains("soundtrack")) return "Classical";
    
    return "Pop";
  }

  Future<String> _detectGenreDynamic(String title, String artist) async {
    try {
      String cleanTitle = title.split('(')[0].split('-')[0].trim();
      String query = Uri.encodeComponent("$artist $cleanTitle");
      final url = "https://itunes.apple.com/search?term=$query&limit=1&entity=song";
      
      final response = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 3));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['resultCount'] > 0) {
          String genre = data['results'][0]['primaryGenreName'] ?? "";
          return _mapGenreToPreset(genre);
        }
      }
    } catch (e) {}
    return _heuristicFallback("$artist $title");
  }

  String _heuristicFallback(String query) {
    query = query.toLowerCase();
    Map<String, int> scores = {
      "Rock": 0, "Hip-Hop": 0, "Regional": 0, "Electronic": 0, "Jazz": 0, "Classical": 0
    };

    if (query.contains("bunbury") || query.contains("heroes del silencio") || query.contains("metallica")) scores["Rock"] = 20;
    if (query.contains("pluma") || query.contains("tito") || query.contains("corridos")) scores["Regional"] = 20;
    if (query.contains("bad bunny") || query.contains("trap") || query.contains("reggaeton")) scores["Hip-Hop"] = 20;

    if (query.contains("rock") || query.contains("metal") || query.contains("indie")) scores["Rock"] = scores["Rock"]! + 5;
    if (query.contains("trap") || query.contains("urban") || query.contains("rap")) scores["Hip-Hop"] = scores["Hip-Hop"]! + 5;
    if (query.contains("mexican") || query.contains("regional") || query.contains("banda")) scores["Regional"] = scores["Regional"]! + 5;

    var winner = scores.entries.reduce((a, b) => a.value > b.value ? a : b);
    return winner.value > 0 ? winner.key : "Pop";
  }

  void setSleepTimer(int minutes) {
    _sleepTimer?.cancel();
    minutesRemaining = minutes;
    if (minutes > 0) {
      _sleepTimer = Timer.periodic(const Duration(minutes: 1), (timer) {
        minutesRemaining--;
        if (minutesRemaining <= 0) {
          toggleMaster(false);
          timer.cancel();
        }
        notifyListeners();
      });
    }
    notifyListeners();
  }

  void setAiEnabled(bool value) {
    isAiEnabled = value;
    _saveSetting('isAiEnabled', value);
    _applyTuning();
    notifyListeners();
  }

  void setBassBoost(double value, {bool save = true}) {
    bassBoost = value;
    if (save) _saveSetting('bassBoost', value);
    _audioChannel.invokeMethod('setBassBoost', {'strength': (value * 10).toInt()});
    _audioChannel.invokeMethod('updateMastering', {
      'bands': bands.values.toList(),
      'bass': bassBoost,
      'limiterGain': loudness,
    });
    notifyListeners();
  }

  void setVirtualizer(double value, {bool save = true}) {
    virtualizer = value;
    if (save) _saveSetting('virtualizer', value);
    _audioChannel.invokeMethod('setVirtualizer', {'strength': (value * 10).toInt()});
    notifyListeners();
  }

  void setLoudness(double value, {bool save = true}) {
    loudness = value;
    if (save) _saveSetting('loudness', value);
    _audioChannel.invokeMethod('setLoudness', {'gain': (value * 20).toInt()});
    _audioChannel.invokeMethod('updateMastering', {
      'bands': bands.values.toList(),
      'bass': bassBoost,
      'limiterGain': loudness,
    });
    notifyListeners();
  }

  void setReverb(int preset) {
    _audioChannel.invokeMethod('setReverb', {'preset': preset});
    notifyListeners();
  }

  void toggleMaster(bool value) {
    isMasterEnabled = value;
    _saveSetting('isMasterEnabled', value);
    _audioChannel.invokeMethod('toggleEffects', {'enabled': value});
    notifyListeners();
  }

  void openBatterySettings() {
    _audioChannel.invokeMethod('openBatterySettings');
  }

  void updateBand(String band, double value) {
    bands[band] = value;
    int bandIdx = bands.keys.toList().indexOf(band);
    _audioChannel.invokeMethod('setBand', {
      'band': bandIdx,
      'level': (value * 100).toInt(),
    });
    // Sincronizar con mastering
    _audioChannel.invokeMethod('updateMastering', {
      'bands': bands.values.toList(),
      'bass': bassBoost,
      'limiterGain': loudness,
    });
    notifyListeners();
  }

  void _updateEngineerNote() {
    if (currentGenre.contains("Rock")) {
      engineerNote = "Compensación armónica activa. Maximizando rango dinámico en frecuencias medias.";
    } else if (currentGenre.contains("Pop")) {
      engineerNote = "Ajuste de sonoridad (LUFS) optimizado para claridad vocal y brillo cristalino.";
    } else if (currentGenre.contains("Hip-Hop")) {
      engineerNote = "Masterización de sub-graves activa. Control de excursión para máxima pegada física.";
    } else if (currentGenre.contains("Electronic")) {
      engineerNote = "Filtro de fase lineal activo. Optimizando transientes para respuesta ultra-rápida.";
    } else if (currentGenre.contains("Jazz") || currentGenre.contains("Classical")) {
      engineerNote = "Recuperación de micro-detalles. Ganancia de compensación para ambiente natural.";
    } else if (currentGenre.contains("Regional")) {
      engineerNote = "Optimización Regional activa. Refuerzo de Tololoche y brillo de requinto optimizado.";
    } else {
      engineerNote = "Firma sonora equilibrada. Ingeniero monitoreando respuesta de frecuencia en tiempo real.";
    }
  }
}

class SpectrumVisualizer extends StatefulWidget {
  final Color color;
  const SpectrumVisualizer({super.key, required this.color});

  @override
  State<SpectrumVisualizer> createState() => _SpectrumVisualizerState();
}

class _SpectrumVisualizerState extends State<SpectrumVisualizer> with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  final List<double> _heights = List.generate(20, (index) => 10.0 + (index % 5) * 10);

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 500))..repeat(reverse: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: List.generate(20, (index) {
            double h = _heights[index] + (_controller.value * 30 * (index % 3 + 1) / 3);
            return Container(
              width: 4,
              height: h.clamp(5.0, 60.0),
              margin: const EdgeInsets.symmetric(horizontal: 2),
              decoration: BoxDecoration(
                color: widget.color.withOpacity(0.7),
                borderRadius: BorderRadius.circular(10),
              ),
            );
          }),
        );
      },
    );
  }
}

class KZSonicProApp extends StatelessWidget {
  const KZSonicProApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'KZ Sonic Pro',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0A0A0C),
        textTheme: GoogleFonts.outfitTextTheme(ThemeData.dark().textTheme),
      ),
      home: const MainScreen(),
    );
  }
}

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  static const EventChannel _metadataChannel = EventChannel('com.antigravity.kz_sonic_pro/music_metadata');
  late AudioPlayer _player;
  bool _isPlaying = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _player.pause();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    const MethodChannel('com.antigravity.kz_sonic_pro/audio').invokeMethod('initEffects');

    _player = AudioPlayer();
    _initAudioSession();
    _setupPlayerListeners();

    _metadataChannel.receiveBroadcastStream().listen((data) {
      if (mounted && data != null) {
        context.read<EqualizerProvider>().updateMetadata(
          data['title'] as String? ?? "Sin Título",
          data['artist'] as String? ?? "Artista Desconocido",
          data['genre'] as String? ?? "",
          art: data['artBytes'] as Uint8List?,
        );
      }
    });
  }

  void _setupPlayerListeners() {
    _player.playerStateStream.listen((state) {
      setState(() => _isPlaying = state.playing);
    });
  }

  Future<void> _initAudioSession() async {
    final session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.music());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _player.dispose();
    super.dispose();
  }

  Future<void> _pickAndPlay() async {
    try {
      final result = await FilePicker.platform.pickFiles(type: FileType.audio);
      if (result == null) return;
      final path = result.files.single.path;
      if (path == null) return;

      await _player.setFilePath(path);
      await _player.play();

      // Actualizar metadata mínima en el provider
      final filename = result.files.single.name;
      context.read<EqualizerProvider>().updateMetadata(filename, 'Local', '');
    } catch (e) {
      debugPrint('Error loading file: $e');
    }
  }

  Future<void> _showSavePresetDialog() async {
    String presetName = '';
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1A1A1F),
        title: const Text('Guardar Preset'),
        content: TextField(
          onChanged: (v) => presetName = v,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(
            hintText: 'Nombre del preset',
            hintStyle: TextStyle(color: Colors.grey),
            enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.blue)),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancelar')),
          TextButton(
            onPressed: () {
              if (presetName.isNotEmpty) {
                context.read<EqualizerProvider>().saveCustomPreset(presetName);
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Preset "$presetName" guardado')));
              }
            },
            child: const Text('Guardar'),
          ),
        ],
      ),
    );
  }

  Future<void> _showLoadPresetDialog() async {
    final provider = context.read<EqualizerProvider>();
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1A1A1F),
      builder: (ctx) => Container(
        color: const Color(0xFF1A1A1F),
        child: provider.customPresets.isEmpty
            ? const Center(child: Text('No hay presets guardados'))
            : ListView(
          children: [
            const Padding(padding: EdgeInsets.all(16), child: Text('Cargar Preset', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
            ...provider.customPresets.keys.map((name) => ListTile(
              title: Text(name),
              trailing: IconButton(
                icon: const Icon(Icons.delete, color: Colors.red),
                onPressed: () {
                  provider.deleteCustomPreset(name);
                  Navigator.pop(ctx);
                },
              ),
              onTap: () {
                provider.loadCustomPreset(name);
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Preset "$name" cargado')));
              },
            )).toList(),
          ],
        ),
      ),
    );
  }

  Future<void> _exportPresets() async {
    final provider = context.read<EqualizerProvider>();
    final json = provider.exportPresetsAsJson();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Presets exportados al portapapeles')),
    );
    debugPrint('Exported Presets JSON: $json');
  }



  @override
  Widget build(BuildContext context) {
    final provider = context.watch<EqualizerProvider>();

    return Scaffold(
      backgroundColor: Colors.black,
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: Padding(
        padding: const EdgeInsets.only(bottom: 20.0),
        child: PopupMenuButton<String>(
          onSelected: (value) {
            if (value == 'play') _pickAndPlay();
            if (value == 'save') _showSavePresetDialog();
            if (value == 'load') _showLoadPresetDialog();
            if (value == 'export') _exportPresets();
          },
          itemBuilder: (BuildContext context) => [
            const PopupMenuItem<String>(value: 'play', child: Row(children: [Icon(Icons.music_note), SizedBox(width: 8), Text('Reproducir')])),
            const PopupMenuItem<String>(value: 'save', child: Row(children: [Icon(Icons.save), SizedBox(width: 8), Text('Guardar Preset')])),
            const PopupMenuItem<String>(value: 'load', child: Row(children: [Icon(Icons.folder_open), SizedBox(width: 8), Text('Cargar Preset')])),
            const PopupMenuItem<String>(value: 'export', child: Row(children: [Icon(Icons.share), SizedBox(width: 8), Text('Exportar')])),
          ],
          child: FloatingActionButton(
            backgroundColor: provider.accentColor,
            child: const Icon(Icons.add, color: Colors.black),
            onPressed: null,
          ),
        ),
      ),
      body: Stack(
        children: [
          // Fondo Atmosférico Dinámico
          AnimatedContainer(
            duration: const Duration(seconds: 2),
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: Alignment.topLeft,
                radius: 1.5,
                colors: [
                  provider.accentColor.withOpacity(0.15),
                  Colors.black,
                ],
              ),
            ),
          ),
          
          SafeArea(
            child: SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Column(
                children: [
                  const SizedBox(height: 20),
                  _buildHeader(provider),
                  const SizedBox(height: 10),
                  _buildHardwareSpectrum(provider),
                  const SizedBox(height: 20),
                  _buildNowPlaying(provider),
                  const SizedBox(height: 20),
                  _buildEngineerAdvice(provider),
                  const SizedBox(height: 15),
                  _buildModeSelector(provider),
                  const SizedBox(height: 20),
                  _buildAiToggle(provider),
                  const SizedBox(height: 25),
                  _buildEqualizer(provider),
                  const SizedBox(height: 100),
                ],
              ),
            ),
          ),
          
          // Navegación Inferior Flotante
          Positioned(
            bottom: 20,
            left: 20,
            right: 20,
            child: _buildBottomNav(provider),
          ),
        ],
      ),
    );
  }

  Widget _buildHardwareSpectrum(EqualizerProvider p) {
    return Container(
      height: 80,
      width: double.infinity,
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.03),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: Colors.white10),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(15),
        child: CustomPaint(
          painter: SpectrumPainter(p.fftData, p.accentColor),
        ),
      ),
    );
  }

  Widget _buildHeader(EqualizerProvider provider) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                gradient: LinearGradient(colors: [provider.accentColor, provider.accentColor.withOpacity(0.5)]),
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Text('KZ', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
            ),
            const SizedBox(width: 10),
            const Text('SONIC PRO', style: TextStyle(fontSize: 18, letterSpacing: 2, fontWeight: FontWeight.w600)),
          ],
        ),
        Row(
          children: [
            if (provider.minutesRemaining > 0)
              Padding(
                padding: const EdgeInsets.only(right: 8.0),
                child: Text('${provider.minutesRemaining}m', style: const TextStyle(fontSize: 12, color: Colors.orange, fontWeight: FontWeight.bold)),
              ),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Transform.scale(
                  scale: 0.7,
                  child: Switch(
                    value: provider.isMasterEnabled,
                    onChanged: (v) => provider.toggleMaster(v),
                    activeColor: provider.accentColor,
                  ),
                ),
                Text(provider.isMasterEnabled ? 'PRO ON' : 'BYPASS', style: TextStyle(fontSize: 8, color: provider.accentColor)),
              ],
            ),
            IconButton(
              icon: const Icon(Icons.timer_outlined, size: 20),
              onPressed: () => _showSleepTimer(context),
            ),
            IconButton(
              icon: const Icon(Icons.security_outlined, size: 20),
              onPressed: () => const MethodChannel('com.antigravity.kz_sonic_pro/settings').invokeMethod('openNotificationSettings'),
            ),
          ],
        ),
      ],
    );
  }

  void _showSleepTimer(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1A1A1F),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) {
        return Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('TEMPORIZADOR DE APAGADO', style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 1)),
              const SizedBox(height: 20),
              Wrap(
                spacing: 10,
                children: [15, 30, 45, 60].map((m) => ActionChip(
                  label: Text('$m min'),
                  onPressed: () {
                    context.read<EqualizerProvider>().setSleepTimer(m);
                    Navigator.pop(ctx);
                  },
                )).toList(),
              ),
              TextButton(onPressed: () => context.read<EqualizerProvider>().setSleepTimer(0), child: const Text('Cancelar', style: TextStyle(color: Colors.red))),
            ],
          ),
        );
      },
    );
  }

  Widget _buildModelSelector(EqualizerProvider provider) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      physics: const BouncingScrollPhysics(),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: provider.modelPresets.keys.map((name) => Padding(
          padding: const EdgeInsets.only(right: 12.0),
          child: _modelTab(name, provider),
        )).toList(),
      ),
    );
  }

  Widget _modelTab(String name, EqualizerProvider provider) {
    bool active = provider.selectedModel == name;
    return GestureDetector(
      onTap: () => provider.setModel(name),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: active ? provider.accentColor.withOpacity(0.1) : Colors.transparent,
          border: Border.all(color: active ? provider.accentColor : Colors.white10),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(name, style: TextStyle(color: active ? provider.accentColor : Colors.grey, fontSize: 12, fontWeight: active ? FontWeight.bold : FontWeight.normal)),
      ),
    );
  }

  Widget _buildNowPlaying(EqualizerProvider provider) {
    return Column(
      children: [
        Stack(
          alignment: Alignment.bottomCenter,
          children: [
            Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(48),
                image: DecorationImage(
                  image: provider.albumArtBytes != null ? MemoryImage(provider.albumArtBytes!) : const NetworkImage('https://images.unsplash.com/photo-1614613535308-eb5fbd3d2c17?q=80&w=1000&auto=format&fit=crop') as ImageProvider,
                  fit: BoxFit.cover,
                ),
                boxShadow: [BoxShadow(color: provider.accentColor.withOpacity(0.3), blurRadius: 40, spreadRadius: 10)],
              ),
            ),
            Container(
              margin: const EdgeInsets.only(bottom: 15),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              decoration: BoxDecoration(
                gradient: LinearGradient(colors: [provider.accentColor, provider.accentColor.withOpacity(0.7)]),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(provider.currentGenre, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
        const SizedBox(height: 20),
        SpectrumVisualizer(color: provider.accentColor),
        const SizedBox(height: 20),
        Text(provider.currentTitle, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold), textAlign: TextAlign.center, maxLines: 1, overflow: TextOverflow.ellipsis),
        Text(provider.currentArtist, style: const TextStyle(fontSize: 16, color: Colors.grey)),
      ],
    );
  }

  Widget _buildEngineerAdvice(EqualizerProvider provider) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: provider.accentColor.withOpacity(0.05),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: provider.accentColor.withOpacity(0.2)),
      ),
      child: Row(
        children: [
          Icon(Icons.psychology, color: provider.accentColor),
          const SizedBox(width: 15),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('INGENIERO DE BOLSILLO', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 1.5, color: provider.accentColor)),
                const SizedBox(height: 5),
                Text(provider.engineerNote, style: const TextStyle(fontSize: 12, color: Colors.white70)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAiToggle(EqualizerProvider provider) {
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.05),
            borderRadius: BorderRadius.circular(24),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Auto-Optimización IA', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  Text('Control total del Ingeniero activo', style: TextStyle(fontSize: 10, color: Colors.grey)),
                ],
              ),
              Switch(value: provider.isAiEnabled, onChanged: (v) => provider.setAiEnabled(v), activeColor: provider.accentColor),
            ],
          ),
        ),
        const SizedBox(height: 10),
        GestureDetector(
          onTap: () => provider.openBatterySettings(),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.orange.withOpacity(0.1),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.orange.withOpacity(0.3)),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.battery_alert, size: 14, color: Colors.orange),
                SizedBox(width: 8),
                Text('Desactivar Ahorro de Energía (Recomendado)', style: TextStyle(fontSize: 10, color: Colors.orange, fontWeight: FontWeight.bold)),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildAdvancedControls(EqualizerProvider provider) {
    return Column(
      children: [
        Row(
          children: [
            Expanded(child: _controlCard('BASS BOOST', provider.bassBoost, (v) => provider.setBassBoost(v), provider.accentColor)),
            const SizedBox(width: 15),
            Expanded(child: _controlCard('VIRTUALIZADOR', provider.virtualizer, (v) => provider.setVirtualizer(v), provider.accentColor.withOpacity(0.7))),
          ],
        ),
        const SizedBox(height: 15),
        _masteringCard(provider),
      ],
    );
  }

  Widget _controlCard(String title, double value, Function(double) onChanged, Color color) {
    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(color: Colors.white.withOpacity(0.05), borderRadius: BorderRadius.circular(24)),
      child: Column(
        children: [
          Text(title, style: const TextStyle(fontSize: 10, color: Colors.grey, fontWeight: FontWeight.bold)),
          Slider(value: value, min: 0, max: 100, onChanged: onChanged, activeColor: color),
          Text('${value.toInt()}%', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }

  Widget _masteringCard(EqualizerProvider provider) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(color: Colors.white.withOpacity(0.05), borderRadius: BorderRadius.circular(24)),
      child: Column(
        children: [
          const Text('GANANCIA MASTER (NARANJA)', style: TextStyle(fontSize: 10, color: Colors.orange, fontWeight: FontWeight.bold, letterSpacing: 1)),
          const SizedBox(height: 10),
          Row(
            children: [
              const Icon(Icons.volume_up, size: 16, color: Colors.orange),
              Expanded(child: Slider(value: provider.loudness, min: 0, max: 100, onChanged: (v) => provider.setLoudness(v), activeColor: Colors.orange)),
              const SizedBox(width: 10),
              const Icon(Icons.apartment, size: 16, color: Colors.purple),
              Switch(value: true, onChanged: (v) => provider.setReverb(v ? 4 : 0), activeColor: Colors.purple),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildEqualizer(EqualizerProvider provider) {
    return SizedBox(
      height: 160,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: provider.bands.keys.map((band) {
          return Column(
            children: [
              Expanded(
                child: RotatedBox(
                  quarterTurns: 3,
                  child: Slider(min: -12, max: 12, value: provider.bands[band]!, onChanged: (v) => provider.updateBand(band, v), activeColor: provider.accentColor),
                ),
              ),
              const SizedBox(height: 8),
              Text(band, style: const TextStyle(fontSize: 10, color: Colors.grey)),
            ],
          );
        }).toList(),
      ),
    );
  }

  Widget _buildHardwareSpectrum(EqualizerProvider p) {
    return Container(
      height: 80,
      width: double.infinity,
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.03),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: Colors.white10),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(15),
        child: CustomPaint(
          painter: SpectrumPainter(p.fftData, p.accentColor),
        ),
      ),
    );
  }

  Widget _buildModeSelector(EqualizerProvider provider) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _modeBtn("STUDIO", !provider.isOutdoor, provider, () => provider.setOutdoor(false)),
        const SizedBox(width: 12),
        _modeBtn("OUTDOOR", provider.isOutdoor, provider, () => provider.setOutdoor(true)),
      ],
    );
  }

  Widget _modeBtn(String label, bool active, EqualizerProvider provider, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 300),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: active ? provider.accentColor : Colors.white10,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: active ? Colors.white30 : Colors.transparent),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? Colors.black : Colors.white60,
            fontSize: 10,
            fontWeight: FontWeight.bold,
            letterSpacing: 1.2,
          ),
        ),
      ),
    );
  }

  Widget _buildBottomNav(EqualizerProvider p) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceAround,
      children: [
        Icon(Icons.play_circle_filled, color: p.accentColor),
        const Icon(Icons.library_music_outlined, color: Colors.grey),
        const Icon(Icons.tune, color: Colors.grey),
      ],
    );
  }
}

class SpectrumPainter extends CustomPainter {
  final List<int> fft;
  final Color color;
  SpectrumPainter(this.fft, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;

    double barWidth = size.width / 32;
    for (int i = 0; i < 32; i++) {
      double h = (fft[i + 2].abs() * size.height) / 100;
      canvas.drawLine(
        Offset(i * barWidth + 3, size.height),
        Offset(i * barWidth + 3, size.height - h.clamp(4.0, size.height)),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(SpectrumPainter oldDelegate) => true;
}
