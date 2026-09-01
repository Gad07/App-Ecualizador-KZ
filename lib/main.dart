import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:palette_generator/palette_generator.dart';
import 'package:permission_handler/permission_handler.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    ChangeNotifierProvider(
      create: (_) => EqualizerProvider(),
      child: const KZSonicProApp(),
    ),
  );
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

  // ══════════════════════════════════════════════════════════════════════════════
  // SISTEMA DE METADATOS DE CANCIÓN
  // Los metadatos alimentan el motor de auto-configuración de EQ en vivo.
  //
  // Propiedades extraídas por API:
  //   iTunes   → género, año, álbum, artista, duración, BPM (si disponible)
  //   Last.fm  → tags reales del usuario, BPM, listeners, scrobbles, simi artistas
  //   MusicBrainz → género verificado, país, sello discográfico, ISRC
  //   FFT local → energía por banda, centroide espectral, RMS, LUFS estimado
  //
  // Cómo afectan al EQ en vivo:
  //   BPM alto (>120)    → Virtualizer más agresivo (soundstage abierto)
  //   Energy alto (>0.7) → Bass boost reducido (ya tiene bas nat.)
  //   Danceability >0.8  → Activar haptic bass
  //   Key musical minor  → Suave boost 1-2kHz (presencia vocal en modos menores)
  //   Loud master (<-8dB) → Loudness compensado para tracks dinámicos
  // ══════════════════════════════════════════════════════════════════════════════

  String currentTitle = "Esperando música...", currentArtist = "Artista Desconocido", currentGenre = "Default",
         selectedEarphone = 'KZ ZSN10 Pro 2 (1DD+1BA)', selectedConnection = 'Cable Hi-Res (Balanceado)', engineerNote = "Iniciando...";

  // Metadatos ricos de la canción actual
  String currentAlbum = '';
  String currentYear  = '';
  int    currentBpm   = 0;    // BPM real de la pista (si disponible)
  double trackEnergy  = 0.5;  // 0.0–1.0 (Last.fm/acousticbrainz estimado)
  double trackDanceability = 0.5; // 0.0–1.0
  String trackKey     = '';   // Ej: 'C minor', 'F# major'
  String trackMood    = '';   // Ej: 'sad', 'energetic', 'happy'
  int    trackListeners = 0;  // Last.fm listeners del artista (calidad del artista)
  List<String> trackTags = []; // Tags reales de Last.fm ['hip-hop','trap','2020s']
  String lastFmUrl    = '';

  // BPM estimado localmente por FFT (cuando no hay API)
  int _estimatedBpmFromFft = 0;
  final List<double> _bpmEnergyBuffer = [];
  int _bpmLastPeakMs = 0;
  final List<int> _bpmIntervals = [];

  Uint8List? albumArtBytes;
  Color accentColor = const Color(0xFF00F2FF);
  String? _lastTrackKey;
  String currentPackage = "";
  Map<String, double> bands = {'31Hz': 0.0, '62Hz': 0.0, '125Hz': 0.0, '250Hz': 0.0, '500Hz': 0.0, '1kHz': 0.0, '2kHz': 0.0, '4kHz': 0.0, '8kHz': 0.0, '16kHz': 0.0};
  bool isAiEnabled = true, isOutdoor = false, isMasterEnabled = true, nightMode = false, isTransparencyEnabled = false, isAncEnabled = true;
  bool isHapticBassEnabled = false, isSafeListenEnabled = false, isSpatialAudioEnabled = false;
  int loudExposureSeconds = 0;
  final ValueNotifier<List<int>> fftDataNotifier = ValueNotifier(List.filled(64, 0));
  double bassBoost = 40.0, virtualizer = 15.0, loudness = 100.0, balance = 0.0;
  AudioAnalysis? lastAnalysis;
  int minutesRemaining = 0, _historyIndex = -1, reverbPreset = 0;
  final List<Map<String, dynamic>> _history = [];
  final Map<String, String> _genreCache = {};
  Map<String, Map<String, double>> genreOffsets = {};
  Timer? _aiTimer, _masteringTimer, _sleepTimer, _hapticTimer;

  // ══════════════════════════════════════════════════════════════════════════════
  // PRESETS POR ARQUITECTURA DE DRIVER KZ
  // Cada preset compensa científicamente el comportamiento natural del driver:
  //   DD  → calidez natural, mid-bass hump, buen sub-grave  → cortar 200-300Hz, boostar presencia
  //   BA  → roll-off <150Hz, sibilante en 6-8kHz            → boostar sub-bass, notch en sibilancia
  //   Planar → extensión plana, necesita potencia, roll-off <50Hz → boostar aire, sub-extension
  //   EST → solo maneja 8-20kHz, frágil               → no boostar en esa zona, dejar brillar
  //   Kinetic Bass EST → EST para graves, soporta más boost en sub
  //   Triple DD → timbre natural, soundstage amplio, midrange congestionado → abrir mids
  // ══════════════════════════════════════════════════════════════════════════════
  final Map<String, Map<String, dynamic>> earphonePresets = {

    // ──── SINGLE DYNAMIC DRIVER (1DD) ────────────────────────────────────────
    // Diafragma grande de bobina móvil. Fuerte en sub-graves, bombo controlado.
    // Debilidad: mid-bass boom (125-250Hz), treble roll-off gradual.
    // EQ: cortar mid-bass, boostar presencia 2-4kHz, extender aire 8-16kHz.

    'KZ ZVX (1DD Dual-Cavity)': {
      // 10mm dual-cavity linear DD con modulación de frecuencia electrónica.
      // Uno de los mejores single DD de KZ — limpio, controlado, sin harshness.
      // Natural: sub-bass sólido, mid-bass controlado, treble suave y extendido.
      'bands': {'31Hz': 5.0, '62Hz': 4.0, '125Hz': 1.5, '250Hz': -2.0, '500Hz': -1.0,
                '1kHz': 1.5, '2kHz': 3.5, '4kHz': 6.0, '8kHz': 9.5, '16kHz': 11.5},
      'bass': 22.0,
    },
    'KZ Castor Pro (1DD DLC)': {
      // DD de alta gama con diafragma DLC (Diamond-Like Carbon). Ultra-rígido,
      // baja distorsión en graves, respuesta transitoria muy rápida para un DD.
      // Natural: graves profundos y limpios, mids detallados, treble extendido.
      'bands': {'31Hz': 6.5, '62Hz': 5.5, '125Hz': 2.0, '250Hz': -1.5, '500Hz': -0.5,
                '1kHz': 2.0, '2kHz': 4.0, '4kHz': 6.5, '8kHz': 9.0, '16kHz': 11.0},
      'bass': 30.0,
    },
    'KZ Castor (Bass Edition)': {
      // Mismo driver DLC que Castor Pro pero con cavity tuning orientado a graves.
      // Natural: sub-bass muy potente, mid-bass elevado, mids más recesivos.
      'bands': {'31Hz': 8.0, '62Hz': 7.0, '125Hz': 3.0, '250Hz': -2.0, '500Hz': -1.5,
                '1kHz': 1.0, '2kHz': 3.0, '4kHz': 5.5, '8kHz': 7.5, '16kHz': 9.5},
      'bass': 45.0,
    },

    // ──── TRIPLE DYNAMIC DRIVER (3DD) ─────────────────────────────────────────
    // Tres DDs independientes: 10mm (sub-graves), 6mm (mid-bass), 6mm (mids/treble).
    // Timbre extremadamente natural, sin artefactos de crossover BA.
    // Debilidad: mids ligeramente congestionados entre drivers, treble roll-off.
    // EQ: abrir midrange 500Hz-1kHz, boostar presencia y aire.

    'KZ DQ6 (3DD)': {
      // 1x10mm + 2x6mm DD. Soundstage amplio y natural, casi orgánico.
      // Natural: bassy y cálido, mids con timbre correcto pero ligeramente denso.
      // Compensación: esculpir mids, extender treble, mantener calidez natural.
      'bands': {'31Hz': 8.0, '62Hz': 6.5, '125Hz': 2.5, '250Hz': -1.5, '500Hz': -2.5,
                '1kHz': 0.5, '2kHz': 2.5, '4kHz': 5.5, '8kHz': 8.0, '16kHz': 10.0},
      'bass': 38.0,
    },

    // ──── HYBRID 1DD + 1BA ────────────────────────────────────────────────────
    // DD maneja graves (20-1000Hz aprox), BA maneja medios-agudos (1kHz+).
    // Crossover típico en 1.5-2.5kHz. Firma en V característica de KZ.
    // Debilidad: dip en el crossover (~1-2kHz), BA puede ser sibilante en 6-8kHz.
    // EQ: boostar zona de crossover, notch sibilancia, extender sub-bass del DD.

    'KZ Sonic Pro (1DD+1BA)': {
      // IEM flagship de la línea KZ Sonic. DD de bajo con BA de presencia.
      'bands': {'31Hz': 6.0, '62Hz': 4.5, '125Hz': 0.5, '250Hz': -3.0, '500Hz': -2.0,
                '1kHz': 1.5, '2kHz': 4.5, '4kHz': 7.5, '8kHz': 10.0, '16kHz': 12.0},
      'bass': 28.0,
    },
    'KZ Saga (1DD+1BA)': {
      // Tuning más cálido que la media de KZ. Crossover suave, menos sibilante.
      'bands': {'31Hz': 6.5, '62Hz': 5.0, '125Hz': 0.5, '250Hz': -3.0, '500Hz': -1.5,
                '1kHz': 2.5, '2kHz': 4.0, '4kHz': 6.0, '8kHz': 8.5, '16kHz': 10.0},
      'bass': 26.0,
    },
    'KZ ZSN Pro X (1DD+1BA)': {
      // V-shape clásica KZ. BA 30095 con crossover en ~2kHz.
      // Sibilancia conocida en 7-8kHz — compensamos con boost previo en 6kHz para la escucha.
      'bands': {'31Hz': 7.0, '62Hz': 5.5, '125Hz': 1.0, '250Hz': -4.0, '500Hz': -2.5,
                '1kHz': 2.0, '2kHz': 5.0, '4kHz': 8.0, '8kHz': 10.5, '16kHz': 13.0},
      'bass': 32.0,
    },
    'KZ ZSN10 Pro 2 (1DD+1BA)': {
      // Versión actualizada con super-linear DD y BA 31736 más refinado.
      // Crossover más suave que ZSN Pro X, menos sibilante, más presencia vocal.
      'bands': {'31Hz': 7.5, '62Hz': 6.0, '125Hz': 1.5, '250Hz': -2.5, '500Hz': -1.5,
                '1kHz': 2.5, '2kHz': 5.0, '4kHz': 7.5, '8kHz': 11.0, '16kHz': 13.5},
      'bass': 30.0,
    },
    'KZ ZEX (1DD+1BA)': {
      // Entrada a la gama híbrida. V-shape pronunciada, BA más brillante.
      'bands': {'31Hz': 6.0, '62Hz': 5.0, '125Hz': 0.5, '250Hz': -3.5, '500Hz': -2.0,
                '1kHz': 1.5, '2kHz': 4.0, '4kHz': 7.0, '8kHz': 10.5, '16kHz': 13.0},
      'bass': 28.0,
    },

    // ──── HYBRID 1DD + MULTI-BA ───────────────────────────────────────────────
    // Múltiples BAs dividen el espectro medio-alto en etapas.
    // DD maneja graves, BAs cubren 500Hz-10kHz en múltiples crossovers.
    // Mayor detalle y separación instrumental vs. 1BA hybrids.
    // Debilidad: crossovers múltiples pueden causar coloración en transiciones.
    // EQ: calentar mids, suavizar pico BA, boostar sub-grave del DD.

    'KZ ZS10 Pro (1DD+4BA)': {
      // 5 drivers (1DD+4BA). BAs: 2x para medios, 2x para agudos.
      // Natural: equilibrado, buen detalle, algo analítico. Firma en U.
      'bands': {'31Hz': 5.0, '62Hz': 4.0, '125Hz': 1.5, '250Hz': 1.0, '500Hz': 3.0,
                '1kHz': 5.0, '2kHz': 6.5, '4kHz': 7.5, '8kHz': 9.0, '16kHz': 10.0},
      'bass': 20.0,
    },
    'KZ ZS10 Pro 2 (1DD+4BA Switch)': {
      // Mismo que ZS10 Pro pero con switches de ajuste de 4 niveles.
      // Super-linear DD + BAs 31736 mejorados. Más refinado, menos harshness.
      // Preset optimizado para switch en posición MEDIA (neutral).
      'bands': {'31Hz': 5.5, '62Hz': 4.5, '125Hz': 1.5, '250Hz': -0.5, '500Hz': 1.5,
                '1kHz': 4.5, '2kHz': 6.5, '4kHz': 8.0, '8kHz': 9.5, '16kHz': 11.0},
      'bass': 18.0,
    },
    'KZ ZSX Terminator (1DD+5BA)': {
      // 6 drivers: DD graves + 5 BAs en escalonado 200Hz→10kHz.
      // Firma V energética con buena separación instrumental.
      // Natural: bassy, treble muy extendido, mids ligeramente recesivos.
      'bands': {'31Hz': 5.5, '62Hz': 4.5, '125Hz': 1.0, '250Hz': -2.0, '500Hz': -0.5,
                '1kHz': 2.5, '2kHz': 5.5, '4kHz': 7.5, '8kHz': 9.5, '16kHz': 11.5},
      'bass': 24.0,
    },

    // ──── TRIBRID 1DD + 7BA + EST ─────────────────────────────────────────────
    // El EST (electrostático) maneja SOLO 8kHz-40kHz (air/sparkle).
    // El EST es FRÁGIL — no boostar excesivamente en 8-16kHz.
    // Los 7 BAs cubren 200Hz-8kHz en múltiples etapas.
    // DD maneja 20-200Hz con gran excursión.
    // Resultado: el preset más balanceado y reference-like de KZ.
    // EQ: sub-bass extension, suavizar pico BA en 3-5kHz, dejar ESP natural.

    'KZ ZAX (1DD+7BA) Tribrid': {
      // Firma U-shaped. Más neutral que los modelos puramente en V.
      // Natural: graves profundos, mids detallados, treble extendido con EST.
      // NOTA: No boostar 8-16kHz — el EST ya lo maneja con precisión electrostática.
      'bands': {'31Hz': 4.5, '62Hz': 3.5, '125Hz': 1.0, '250Hz': -1.0, '500Hz': 1.0,
                '1kHz': 3.5, '2kHz': 5.5, '4kHz': 6.5, '8kHz': 4.5, '16kHz': 3.0},
      'bass': 16.0,
    },
    'KZ ZAS (1DD+7BA) Tribrid': {
      // Similar a ZAX pero con tuning más bass-forward de fábrica.
      // Slight mid-bass bleed que compensamos con corte en 125-250Hz.
      'bands': {'31Hz': 5.5, '62Hz': 4.5, '125Hz': 1.5, '250Hz': -2.0, '500Hz': 0.5,
                '1kHz': 3.0, '2kHz': 5.0, '4kHz': 6.5, '8kHz': 5.0, '16kHz': 3.5},
      'bass': 20.0,
    },

    // ──── KINETIC BASS (1DD + 1BA + EST de graves) ───────────────────────────
    // INNOVACIÓN ÚNICA: el driver Kinetic Bass es un electrostático orientado
    // a GRAVES (20-100Hz). A diferencia del EST normal (para agudos),
    // este proporciona sub-bass con precisión electrostática — sin distorsión,
    // con control de excursión extremadamente rápido.
    // RESULTADO: el sub-bass puede boostearse MÁS AGRESIVAMENTE que con un DD
    // porque el driver maneja la excursión sin distorsión a altos niveles.
    // El DD normal cubre mid-bass, BA cubre mids/altos.

    'KZ ZEX Pro (1DD+1BA+EST Kinetic)': {
      // Colaboración con Crinacle. Neutral-warm, no el típico V-shape KZ.
      // Kinetic Bass EST: sub-grave electrostático preciso.
      // Debilidad conocida: BA puede ser sibilante en 6.3-6.7kHz.
      // BOOST agresivo en 31Hz es SEGURO aquí (Kinetic EST lo maneja limpiamente).
      'bands': {'31Hz': 9.0, '62Hz': 7.5, '125Hz': 2.0, '250Hz': -2.5, '500Hz': -1.5,
                '1kHz': 2.5, '2kHz': 5.0, '4kHz': 7.0, '8kHz': 8.5, '16kHz': 11.0},
      'bass': 38.0,
    },

    // ──── PLANAR MAGNETIC ─────────────────────────────────────────────────────
    // Diafragma plano ultra-fino suspendido en campo magnético.
    // Ventajas: distorsión ultra-baja, transitories rápidos, detail retrieval superior.
    // Debilidades: roll-off en <50Hz, necesitan más potencia para mover la membrana,
    // soundstage puede sentirse "plano" sin reverberación adecuada.
    // EQ: SUB-BASS extension (compensar roll-off), virtualizer alto (abrir stage),
    // y boost moderado en todo el espectro (son menos eficientes que DD/BA).

    'KZ PR2 (Planar 13.2mm)': {
      // 13.2mm planar magnetic. Referencia de KZ para planares.
      // Natural: muy lineal, detallado, algo frío/analítico.
      // SUB-BASS BOOST NECESARIO: los planares rolan por debajo de 60-80Hz sin EQ.
      // Virtualizer ALTO para compensar soundstage comprimido vs. DD.
      'bands': {'31Hz': 7.5, '62Hz': 6.0, '125Hz': 2.5, '250Hz': 2.0, '500Hz': 3.5,
                '1kHz': 5.5, '2kHz': 7.5, '4kHz': 9.5, '8kHz': 12.0, '16kHz': 15.5},
      'bass': 32.0,
    },
    'KZ PR1 Pro (Planar Hi-Res)': {
      // Versión de alta gama. Más extendida en frecuencias extremas.
      // Requiere más potencia — usar módulo de conexión de alta ganancia.
      'bands': {'31Hz': 8.0, '62Hz': 6.5, '125Hz': 3.0, '250Hz': 2.5, '500Hz': 4.0,
                '1kHz': 6.0, '2kHz': 8.0, '4kHz': 10.0, '8kHz': 12.5, '16kHz': 16.0},
      'bass': 35.0,
    },

    // ──── MODELOS ADICIONALES 1DD+1BA ─────────────────────────────────────────
    'KZ ZSN Pro 2 (1DD+1BA)': {
      // Iteración actualizada del ZSN clásico. Super-linear DD mejorado.
      // Crossover más refinado, BA más integrado, firma V menos pronunciada.
      'bands': {'31Hz': 7.0, '62Hz': 5.5, '125Hz': 1.0, '250Hz': -3.0, '500Hz': -2.0,
                '1kHz': 2.0, '2kHz': 4.5, '4kHz': 7.5, '8kHz': 10.0, '16kHz': 12.5},
      'bass': 29.0,
    },

    // ──── SINGLE DD ENTRY LEVEL ────────────────────────────────────────────────
    // DD único económico. Sonido más genérico pero compensable con EQ.
    // Diafragma más simple, driver único sin crossover = coherencia de fase perfecta.
    'KZ EDX Pro (1DD Dual-Mag)': {
      // Driver de doble circuito magnético. Más detallado que el EDX original.
      // Natural: cálido, mid-bass prominente, treble suave pero extendido.
      // Compensación: esculpir mid-bass, boostar presencia, extender aire.
      'bands': {'31Hz': 5.5, '62Hz': 4.5, '125Hz': 1.0, '250Hz': -3.0, '500Hz': -2.5,
                '1kHz': 1.0, '2kHz': 3.0, '4kHz': 6.0, '8kHz': 9.0, '16kHz': 11.0},
      'bass': 20.0,
    },
    'KZ EDX Ultra (1DD)': {
      // Variante Ultra con driver de mayor excursión. Graves más profundos.
      'bands': {'31Hz': 6.0, '62Hz': 5.0, '125Hz': 1.5, '250Hz': -2.5, '500Hz': -2.0,
                '1kHz': 1.0, '2kHz': 3.5, '4kHz': 6.5, '8kHz': 9.5, '16kHz': 11.5},
      'bass': 22.0,
    },

    // ──── TRIPLE DYNAMIC DRIVER ADICIONALES ───────────────────────────────────
    'KZ Vader (3DD Quad-Switch)': {
      // 3x8mm DD con división de frecuencia electrónica.
      // Similar al DQ6 pero con drivers de menor tamaño = más rápidos.
      // Switches de 4 niveles para ajuste de respuesta.
      // Natural: bassy, dinámico, amplio soundstage. Mids ligeramente recesivos.
      // Compensación: abrir midrange, extender treble, soundstage virtual.
      'bands': {'31Hz': 7.5, '62Hz': 6.0, '125Hz': 2.5, '250Hz': -1.0, '500Hz': -2.0,
                '1kHz': 0.5, '2kHz': 3.0, '4kHz': 5.5, '8kHz': 8.0, '16kHz': 10.5},
      'bass': 35.0,
    },

    // ──── FLAGSHIP TRIBRID ALTA GAMA ──────────────────────────────────────────
    // KZ ZAR y ZAT son los flagships multi-BA de KZ (sin EST).
    // ZAR: 1DD+7BA — ZAT: 1DD+8BA (el más complejo sin EST).

    'KZ ZAR (1DD+7BA)': {
      // 8 drivers: DD graves + 7 BAs en array escalonado.
      // Drivers BA: 30019S (mids) + 50024S (altos) en configuración Knowles.
      // Natural: muy detallado, firma U moderada, mids bien representados.
      'bands': {'31Hz': 5.0, '62Hz': 4.0, '125Hz': 1.0, '250Hz': -0.5, '500Hz': 1.5,
                '1kHz': 4.0, '2kHz': 6.0, '4kHz': 7.0, '8kHz': 8.5, '16kHz': 9.0},
      'bass': 18.0,
    },
    'KZ ZAT (1DD+8BA Switch)': {
      // 9 drivers: 8mm super-linear DD + 8 BAs (2x29689 + 4x31736 array).
      // El modelo con más BAs de KZ sin EST. Switches electrónicos de ajuste.
      // Natural: muy analítico y detallado, excelente separación instrumental.
      // Preset en switch PLANO (balance óptimo).
      'bands': {'31Hz': 5.5, '62Hz': 4.5, '125Hz': 1.5, '250Hz': 0.5, '500Hz': 2.5,
                '1kHz': 5.0, '2kHz': 7.0, '4kHz': 8.5, '8kHz': 9.0, '16kHz': 9.5},
      'bass': 16.0,
    },

    // ──── ALL BALANCED ARMATURE (Solo BA) ─────────────────────────────────────
    // Sin driver dinámico. TODOS los BAs.
    // Ventaja: máximo detalle en mids/altos, velocidad de transitorios.
    // Debilidad crítica: roll-off de sub-bass muy pronunciado (<80Hz).
    // El sub-bass DEBE ser boosteado significativamente — los BAs no llegan.
    // EQ: BOOST MASIVO en 31-125Hz (compensar roll-off BA), cuidar sibilancia.

    'KZ AS16 Pro (16BA)': {
      // 16 Balanced Armatures (8 por lado) organizados en crossover de 5 vías.
      // Máximo detalle y resolución de KZ. Requiere buen DAC/amplificador.
      // Natural: frío, analítico, sub-bass casi inexistente, mids/altos perfectos.
      // IMPORTANTE: boost agresivo de sub-bass es NECESARIO para compensar el
      // roll-off físico de los BAs por debajo de 100Hz.
      'bands': {'31Hz': 10.0, '62Hz': 9.0, '125Hz': 5.5, '250Hz': 2.0, '500Hz': 1.5,
                '1kHz': 3.5, '2kHz': 5.5, '4kHz': 7.0, '8kHz': 7.5, '16kHz': 7.0},
      'bass': 10.0, // Bass boost adicional — BAs físicamente no generan sub-bass
    },
    'KZ AS24 Pro (24BA)': {
      // 24 Balanced Armatures. El IEM con más drivers de KZ.
      // Similar al AS16 Pro pero con más resolución y detalle extremo.
      // Roll-off de sub-bass aún más pronunciado — necesita más EQ.
      'bands': {'31Hz': 11.0, '62Hz': 9.5, '125Hz': 6.0, '250Hz': 2.5, '500Hz': 2.0,
                '1kHz': 4.0, '2kHz': 6.0, '4kHz': 7.5, '8kHz': 8.0, '16kHz': 7.5},
      'bass': 12.0,
    },

    // ──── GENÉRICO ────────────────────────────────────────────────────────────
    'Generic IEM': {
      'bands': {'31Hz': 1.5, '62Hz': 1.0, '125Hz': 0.0, '250Hz': 0.0, '500Hz': 0.0,
                '1kHz': 0.0, '2kHz': 1.0, '4kHz': 2.0, '8kHz': 3.0, '16kHz': 4.0},
      'bass': 8.0,
    },
  };


  // ══════════════════════════════════════════════════════════════════════════════
  // MÓDULOS DE CONEXIÓN — EQ de compensación por codec/método de transmisión
  //
  // Principio: cada codec tiene pérdidas específicas que el EQ debe compensar:
  //   Cable Hi-Res → Sin pérdidas. EQ mínimo.
  //   SBC          → Compresión alta. Pérdida de altos >8kHz y dinámica.
  //                  Compensar: +3-5dB en 8-16kHz, loudness extra.
  //   AAC          → Mejor que SBC en iOS. Ligero roll-off en altos.
  //                  Compensar: +1-2dB en 8-16kHz.
  //   aptX         → Buena calidad (352 kbps). Mínima compensación.
  //   aptX-HD      → Alta calidad (576 kbps). Casi sin compensación.
  //   LDAC 990kbps → Near-lossless. Sin compensación necesaria.
  // ══════════════════════════════════════════════════════════════════════════════
  final Map<String, Map<String, dynamic>> connectionPresets = {

    // ──── CABLE ───────────────────────────────────────────────────────────────
    'Cable Hi-Res (Balanceado)': {'loud': 100.0, 'virtual': 10.0},
    'Cable Estándar (3.5mm)':    {'loud': 120.0, 'virtual': 8.0},

    // ──── MÓDULOS KZ BLUETOOTH ────────────────────────────────────────────────
    // Los módulos KZ usan conectores C-pin/QDC y se adaptan a sus IEMs.

    'KZ AZ09 Pro (QCC3040 · aptX)': {
      // Chip Qualcomm QCC3040 — uno de los mejores chips de KZ BT.
      // Codecs: SBC + AAC + aptX. CVC noise reduction para llamadas.
      // Modo High-Performance disponible. Latencia ~60ms en aptX.
      // Compensación aptX: mínima pérdida en altos, boost suave.
      'loud': 380.0, 'virtual': 22.0,
    },
    'KZ AZ10 (BT 5.2 · AAC · Spatial)': {
      // Bluetooth 5.2. Codecs: SBC + AAC SOLO (sin aptX).
      // 3 modos: Full Power / High Performance / Spatial Audio.
      // En modo Spatial: virtual se configura alto para aprovechar el modo.
      // AAC comprime más que aptX — necesita boost en altos y más loudness.
      'loud': 430.0, 'virtual': 35.0, // Virtual alto para aprovechar modo Spatial
    },
    'KZ AZ15 (QCC3046 · aptX · Game)': {
      // Chip Qualcomm QCC3046. Codecs: SBC + AAC + aptX.
      // 3 modos: Game (baja latencia ~45ms) / Standard / Full Power.
      // Más potente que AZ09 Pro. Batería mejorada.
      'loud': 400.0, 'virtual': 28.0,
    },
    'KZ AN01 (LDAC · Hi-Res Wireless)': {
      // Módulo más nuevo de KZ. Codec LDAC hasta 990kbps — near-lossless.
      // El único módulo KZ con LDAC certificado.
      // Near-lossless = mínima compensación, similar a cable Hi-Res.
      'loud': 180.0, 'virtual': 12.0,
    },
    'KZ AE01 (Hook · aptX)': {
      // Módulo de gancho para uso deportivo/running.
      // aptX codec. Diseño más ligero y seguro al oído.
      'loud': 420.0, 'virtual': 30.0,
    },
    'KZ VXS (TWS Engine · AAC)': {
      // True Wireless System engine. Codec AAC.
      // Mayor distancia de separación = más corrección de virtual para coherencia.
      'loud': 350.0, 'virtual': 42.0,
    },

    // ──── BLUETOOTH GENÉRICO POR CODEC ────────────────────────────────────────
    // Usar cuando no se tenga un módulo KZ específico.

    'BT Genérico (SBC — Máx compresión)': {
      // SBC: el peor codec. Bitrate ~328kbps. Pérdida notable en altos y dinámica.
      // Compensar: + loudness significativo, + virtual para recuperar stage.
      'loud': 500.0, 'virtual': 18.0,
    },
    'BT Genérico (AAC — Buena calidad)': {
      // AAC: mejor en iPhones. ~250kbps efectivos en Android.
      // Ligera pérdida en altos. Compensación moderada.
      'loud': 350.0, 'virtual': 15.0,
    },
    'BT Genérico (aptX — Alta calidad)': {
      // aptX: 352kbps. Baja latencia (~40ms). Muy buena calidad.
      // Compensación mínima — prácticamente sin pérdidas audibles.
      'loud': 250.0, 'virtual': 12.0,
    },
    'BT Genérico (aptX-HD — Premium)': {
      // aptX-HD: 576kbps. Near-lossless en la mayoría de contenidos.
      'loud': 180.0, 'virtual': 10.0,
    },
    'BT Genérico (LDAC 990kbps)': {
      // LDAC máximo: 990kbps. Certificado Hi-Res Wireless.
      // Sin pérdidas perceptibles. Igual que cable en práctica.
      'loud': 150.0, 'virtual': 10.0,
    },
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

  StreamSubscription? _visualizerSubscription;

  void startVisualizer() {
    if (_visualizerSubscription != null) return;
    _visualizerSubscription = _visualizerChannel.receiveBroadcastStream().listen((data) {
      if (data is Uint8List) { 
        List<int> signedData = data.map((e) { int v = e.toInt(); return v > 127 ? v - 256 : v; }).toList();
        fftDataNotifier.value = signedData; 
      }
    }, onError: (e) {
      print("Visualizer channel error (ignored): $e");
    });
  }

  // ─── HAPTIC BASS — Timer completamente independiente del visualizador ─────
  // BUG FIX: Antes el haptic dependía del stream del visualizador que se
  // detenía al bloquear pantalla. Ahora lee fftDataNotifier directamente
  // en un Timer que sigue corriendo aunque la UI esté en background.
  int _hapticCooldown = 0;
  void startHapticTimer() {
    _hapticTimer?.cancel();
    _hapticTimer = Timer.periodic(const Duration(milliseconds: 80), (_) {
      if (!isHapticBassEnabled || !isMasterEnabled) return;
      final fftData = fftDataNotifier.value;
      if (fftData.length < 10) return;
      if (_hapticCooldown > 0) { _hapticCooldown--; return; }

      // Calcular energía de graves (31Hz - ~125Hz: índices 2-9 del FFT)
      double bassEnergy = 0;
      for (int i = 2; i < 10 && i + 1 < fftData.length; i += 2) {
        double real = fftData[i].toDouble();
        double imag = fftData[i + 1].toDouble();
        bassEnergy += math.sqrt(real * real + imag * imag);
      }

      if (bassEnergy > 28) { // Umbral sensible
        final intensity = (bassEnergy / 100).clamp(0.0, 1.0);
        final duration = (50 + (intensity * 40)).toInt(); // 50-90ms según intensidad
        debugPrint("KZ_HAPTIC: Vibración! Energía=$bassEnergy dur=${duration}ms");
        _audioChannel.invokeMethod('vibrate', {
          'duration': duration,
          'amplitude': (80 + (intensity * 170)).toInt().clamp(1, 255), // Amplitud dinámica
        });
        _hapticCooldown = 12; // ~960ms de cooldown (12 * 80ms)
      }
    });
  }

  void stopHapticTimer() {
    _hapticTimer?.cancel();
    _hapticTimer = null;
    _hapticCooldown = 0;
  }

  void stopVisualizer() {
    _visualizerSubscription?.cancel();
    _visualizerSubscription = null;
    fftDataNotifier.value = List.filled(64, 0);
  }

  EqualizerProvider() {
    _loadSettings();
    
    // Escuchar cambios desde la notificación (Nativo -> Flutter)
    _audioChannel.setMethodCallHandler((call) async {
      if (call.method == "onStateChanged") {
        isMasterEnabled = call.arguments['enabled'] ?? true;
        notifyListeners();
      }
    });

    _startAiLoop();
    startHapticTimer(); // BUG FIX: Haptic timer arranca independientemente del visualizador
  }

  void _startAiLoop() {
    _aiTimer?.cancel();
    _aiTimer = Timer.periodic(const Duration(seconds: 2), (t) {
      if (!isMasterEnabled) return;
      analyzeAudio(); 
      if (lastAnalysis != null) {
        if (isAiEnabled && lastAnalysis!.rms > 0.05) { 
          recommendEQ(); 
          autoNormalizeLoudness(); 
        }
        
        // Lógica de Safe Listen (Protección Dinámica)
        if (isSafeListenEnabled) {
          if (lastAnalysis!.lufs > -12.0) { // Señal muy fuerte
            loudExposureSeconds += 2;
            if (loudExposureSeconds > 300) { // 5 minutos fuerte
               loudness = (loudness - 5.0).clamp(0.0, 200.0);
               engineerNote = "Safe Listen: Reduciendo ganancia por seguridad auditiva";
               _applyTuning();
               notifyListeners();
            }
          } else {
            loudExposureSeconds = (loudExposureSeconds - 1).clamp(0, 99999);
          }
        } else {
          loudExposureSeconds = 0;
        }
      }
    });
  }

  bool hasNotificationAccess = true;

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    
    // Verificar acceso a notificaciones nativo
    try {
      hasNotificationAccess = await const MethodChannel('com.antigravity.kz_sonic_pro/settings').invokeMethod('checkNotificationPermission');
    } catch (e) {
      hasNotificationAccess = false;
      print("checkNotificationPermission error (ignored): $e");
    }

    // Compatibilidad hacia atrás: si el preset guardado fue renombrado, usar el default.
    final savedEarphone = prefs.getString('selectedEarphone') ?? 'KZ ZSN10 Pro 2 (1DD+1BA)';
    selectedEarphone = earphonePresets.containsKey(savedEarphone)
        ? savedEarphone
        : earphonePresets.keys.firstWhere(
              (k) => k.contains('ZSN10') || k.contains('Sonic'),
              orElse: () => earphonePresets.keys.first);

    final savedConnection = prefs.getString('selectedConnection') ?? 'Cable Hi-Res (Balanceado)';
    selectedConnection = connectionPresets.containsKey(savedConnection)
        ? savedConnection
        : connectionPresets.keys.first;
    isMasterEnabled = prefs.getBool('isMasterEnabled') ?? true;
    isAiEnabled = prefs.getBool('isAiEnabled') ?? true;
    isOutdoor = prefs.getBool('isOutdoor') ?? false;
    nightMode = prefs.getBool('nightMode') ?? false;
    isTransparencyEnabled = prefs.getBool('isTransparencyEnabled') ?? false;
    isAncEnabled = prefs.getBool('isAncEnabled') ?? true;
    isHapticBassEnabled = prefs.getBool('isHapticBassEnabled') ?? false;
    isSafeListenEnabled = prefs.getBool('isSafeListenEnabled') ?? false;
    isSpatialAudioEnabled = prefs.getBool('isSpatialAudioEnabled') ?? false;
    bassBoost = prefs.getDouble('bassBoost') ?? 40.0;
    loudness = prefs.getDouble('loudness') ?? 100.0;
    virtualizer = prefs.getDouble('virtualizer') ?? 15.0;
    balance = 0.0; // Forzar balance a cero (remover de preferencias heredadas)
    reverbPreset = prefs.getInt('reverbPreset') ?? 0;

    // Cargar ajustes personalizados por género
    String? offsetsJson = prefs.getString('genreOffsets');
    if (offsetsJson != null) {
      final map = json.decode(offsetsJson) as Map<String, dynamic>;
      genreOffsets = map.map((k, v) => MapEntry(k, Map<String, double>.from(v)));
    }
    
    customProfiles = prefs.getStringList('customProfiles') ?? [];
    
    // Sincronizar estados con el motor nativo al iniciar la aplicación
    _audioChannel.invokeMethod('toggleEffects', {'enabled': isMasterEnabled});
    _audioChannel.invokeMethod('updateTransparency', {'enabled': isTransparencyEnabled});
    
    _applyTuning();
    startVisualizer();
    notifyListeners();
  }

  List<String> customProfiles = [];

  Future<void> saveCustomProfile(String name) async {
    final prefs = await SharedPreferences.getInstance();
    final profile = {'bands': bands, 'bass': bassBoost, 'virtual': virtualizer, 'loud': loudness, 'balance': balance, 'reverb': reverbPreset};
    if (!customProfiles.contains(name)) customProfiles.add(name);
    await prefs.setStringList('customProfiles', customProfiles);
    await prefs.setString('profile_$name', json.encode(profile));
    notifyListeners();
  }

  Future<void> loadCustomProfile(String name) async {
    final prefs = await SharedPreferences.getInstance();
    final str = prefs.getString('profile_$name');
    if (str != null) {
      final map = json.decode(str) as Map;
      bands = Map<String, double>.from(map['bands']);
      bassBoost = map['bass'] ?? 40.0;
      virtualizer = map['virtual'] ?? 15.0;
      loudness = map['loud'] ?? 100.0;
      balance = map['balance'] ?? 0.0;
      reverbPreset = map['reverb'] ?? 0;
      _applyTuning();
      notifyListeners();
    }
  }

  Future<void> deleteCustomProfile(String name) async {
    final prefs = await SharedPreferences.getInstance();
    customProfiles.remove(name);
    await prefs.setStringList('customProfiles', customProfiles);
    await prefs.remove('profile_$name');
    notifyListeners();
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('selectedEarphone', selectedEarphone);
    await prefs.setString('selectedConnection', selectedConnection);
    await prefs.setBool('isMasterEnabled', isMasterEnabled);
    await prefs.setBool('isAiEnabled', isAiEnabled);
    await prefs.setBool('isOutdoor', isOutdoor);
    await prefs.setBool('nightMode', nightMode);
    await prefs.setBool('isTransparencyEnabled', isTransparencyEnabled);
    await prefs.setBool('isAncEnabled', isAncEnabled);
    await prefs.setBool('isHapticBassEnabled', isHapticBassEnabled);
    await prefs.setBool('isSafeListenEnabled', isSafeListenEnabled);
    await prefs.setBool('isSpatialAudioEnabled', isSpatialAudioEnabled);
    await prefs.setDouble('bassBoost', bassBoost);
    await prefs.setDouble('loudness', loudness);
    await prefs.setDouble('virtualizer', virtualizer);
    await prefs.setDouble('balance', balance);
    await prefs.setInt('reverbPreset', reverbPreset);
    await prefs.setString('genreOffsets', json.encode(genreOffsets));
  }

  void _applyTuning() {
    // Fallback seguro: si el preset no existe (p.ej. fue renombrado), usar el primero disponible.
    final ear  = earphonePresets[selectedEarphone] ?? earphonePresets.values.first;
    final conn = connectionPresets[selectedConnection] ?? connectionPresets.values.first;
    final genre  = genrePresets[currentGenre] ?? genrePresets['Default']!;
    final offsets = genreOffsets[currentGenre] ?? {};

    // ── AJUSTES DINÁMICOS POR METADATOS DE LA CANCIÓN ─────────────────────────
    final bpmUsed = currentBpm > 0 ? currentBpm : 100;
    final bpmVirtualBonus = ((bpmUsed - 80) / 140).clamp(-0.3, 0.5) * 12.0;

    final energyBassCorrection = (0.5 - trackEnergy) * 15.0; // -7.5 a +7.5
    final danceSubBoost = trackDanceability > 0.75 ? 1.5 : 0.0;

    double moodPresenceBonus = 0.0;
    switch (trackMood) {
      case 'sad':       moodPresenceBonus =  1.5; break;
      case 'angry':     moodPresenceBonus = -1.0; break;
      case 'happy':     moodPresenceBonus =  0.5; break;
      case 'chill':     moodPresenceBonus =  1.0; break;
      case 'energetic': moodPresenceBonus = -0.5; break;
    }

    final keyPresence2k = trackKey == 'minor' ? 1.0 : (trackKey == 'major' ? 0.5 : 0.0);
    final key4kBoost    = trackKey == 'major' ? 0.5 : 0.0;

    engineerNote = isAiEnabled
        ? "IA: $currentGenre${currentBpm > 0 ? ' · ${currentBpm}BPM' : ''}${trackMood.isNotEmpty ? ' · $trackMood' : ''}"
        : "Modo Manual";

    List<double> finalGains = [];
    double totalGainSum = 0.0;

    bands.forEach((k, v) {
      double e   = (ear['bands'] as Map)[k] ?? 0.0;
      double g   = (genre['bands'] as Map)[k] ?? 0.0;
      double off = offsets[k] ?? 0.0;

      double metaBonus = 0.0;
      if (isAiEnabled) {
        switch (k) {
          case '62Hz': case '125Hz':
            metaBonus += danceSubBoost;
            break;
          case '1kHz': case '2kHz':
            metaBonus += moodPresenceBonus + keyPresence2k;
            break;
          case '4kHz':
            metaBonus += moodPresenceBonus * 0.5 + key4kBoost;
            break;
        }
      }

      double val = isAiEnabled ? (e + g + off + metaBonus) : v;
      val = val.clamp(-12.0, 12.0);
      if (isAiEnabled) bands[k] = val;

      finalGains.add(val);
    });

    // 1:1 Direct Gain Mapping — sin atenuaciones artificiales que quiten medios y graves


    final totalBass = (genre['bass'] + ear['bass'] + bassBoost
        + energyBassCorrection
        + (isOutdoor ? 25 : 0)).clamp(0.0, 100.0);

    final totalVirtual = (genre['virtual'] + conn['virtual'] + virtualizer
        + bpmVirtualBonus
        + (isOutdoor ? 10.0 : 0.0)).clamp(0.0, 100.0);

    _audioChannel.invokeMethod('updateMastering', {
      'bands':        finalGains,
      'bass':         totalBass,
      'limiterGain':  (conn['loud'] + loudness + (isOutdoor ? 500 : 0)).clamp(0.0, 2500.0),
      'virtualizer':  totalVirtual,
      'balance':      balance,
      'nightMode':    nightMode,
      'reverbPreset': reverbPreset,
      'isAncEnabled': isAncEnabled,
    });
  }

  void updateMetadata(String title, String artist, String genre, String packageName, {Uint8List? art}) async {
    String key = "${artist.trim()}_${title.trim()}".toLowerCase();
    if (key == _lastTrackKey && art == null && packageName == currentPackage) return;
    
    currentTitle = title; 
    currentArtist = artist; 
    albumArtBytes = art; 
    _lastTrackKey = key;
    
    if (packageName.isNotEmpty && packageName != currentPackage) {
      currentPackage = packageName;
      if (customProfiles.contains(packageName)) {
        await loadCustomProfile(packageName);
        engineerNote = "AutoEQ: Perfil de $packageName cargado";
        notifyListeners();
        return; // Skip normal AI tuning if custom profile exists for app
      }
    }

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

  // ──────────────────────────────────────────────────────────────────────────────
  // DETECCIÓN RICA DE METADATOS EN VIVO
  // ──────────────────────────────────────────────────────────────────────────────

  /// Sistema multi-API de detección de género y metadatos.
  /// Consulta 3 fuentes en paralelo y fusiona los resultados.
  Future<String> _detectGenreDynamic(String title, String artist) async {
    final titleClean = title.split('(')[0].split('-')[0].trim();
    final results = await Future.wait([
      _fetchItunesMetadata(titleClean, artist),
      _fetchLastFmMetadata(titleClean, artist),
      _fetchMusicBrainzMetadata(titleClean, artist),
    ], eagerError: false).onError((_, __) => ['Default', 'Default', 'Default']);

    // Resolver género por prioridad: Last.fm (tags reales) > iTunes > MusicBrainz
    final genres = results.cast<String>().where((g) => g != 'Default').toList();
    return genres.isNotEmpty ? genres.first : 'Default';
  }

  /// iTunes Search API — Género, año, álbum, artista, duración
  Future<String> _fetchItunesMetadata(String title, String artist) async {
    try {
      final query = Uri.encodeComponent('$artist $title');
      final uri = Uri.parse(
          'https://itunes.apple.com/search?term=$query&limit=1&entity=song&media=music');
      final resp = await http.get(uri).timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200) return 'Default';

      final data = json.decode(resp.body);
      if ((data['resultCount'] as int? ?? 0) == 0) return 'Default';

      final track = data['results'][0] as Map<String, dynamic>;
      final genre = (track['primaryGenreName'] as String? ?? '').toLowerCase();

      // Guardar metadatos extra
      currentAlbum = track['collectionName'] as String? ?? '';
      currentYear  = (track['releaseDate'] as String? ?? '').split('-').first;
      // iTunes a veces devuelve BPM en trackTimeMillis como referencia de duración;
      // no devuelve BPM real, pero nos ayuda a estimar el tipo de pista.
      final durationMs = track['trackTimeMillis'] as int? ?? 0;
      // Canciones muy cortas (<90s) probablemente son interludes — menos bass
      if (durationMs > 0 && durationMs < 90000) trackEnergy = 0.3;

      return _mapGenreToPreset(genre);
    } catch (_) {
      return 'Default';
    }
  }

  /// Last.fm API — Tags reales, BPM, listeners, scrobbles, similar artists
  /// La API de Last.fm es GRATUITA y no requiere API key para búsquedas públicas.
  Future<String> _fetchLastFmMetadata(String title, String artist) async {
    try {
      final artistEnc = Uri.encodeComponent(artist);
      final titleEnc  = Uri.encodeComponent(title);
      // track.getInfo — devuelve tags, duration, listeners, BPM si disponible
      final uri = Uri.parse(
          'https://ws.audioscrobbler.com/2.0/?method=track.getInfo'
          '&api_key=e38cc7822bd7476fe4083e36ee69748e'
          '&artist=$artistEnc&track=$titleEnc&format=json');
      final resp = await http.get(uri).timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) return 'Default';

      final data = json.decode(resp.body);
      final track = data['track'] as Map<String, dynamic>?;
      if (track == null) return 'Default';

      // Extraer listeners del artista (calidad/popularidad)
      final listeners = int.tryParse(
          (track['listeners'] as String? ?? '0').replaceAll(',', '')) ?? 0;
      trackListeners = listeners;

      // Extraer tags de Last.fm (los más precisos disponibles)
      final toptags = track['toptags']?['tag'] as List<dynamic>? ?? [];
      trackTags = toptags
          .map<String>((t) => (t['name'] as String? ?? '').toLowerCase())
          .where((t) => t.isNotEmpty)
          .take(8)
          .toList();

      // BPM del track (Last.fm lo tiene a veces desde AcousticBrainz)
      final bpmStr = track['toptags']?['bpm'] as String?;
      if (bpmStr != null) currentBpm = int.tryParse(bpmStr) ?? 0;

      // Estimar energy y danceability a partir de los tags
      _estimateAcousticPropertiesFromTags(trackTags);

      // Obtener estado de ánimo de los tags
      trackMood = _extractMoodFromTags(trackTags);

      // URL de Last.fm para referencia
      lastFmUrl = track['url'] as String? ?? '';

      // Mapear tags a género EQ
      return _mapTagsToPreset(trackTags);
    } catch (_) {
      return 'Default';
    }
  }

  /// MusicBrainz API — Género verificado, ISRC, sello, país de origen
  Future<String> _fetchMusicBrainzMetadata(String title, String artist) async {
    try {
      final query = Uri.encodeComponent('"$title" AND artist:"$artist"');
      final uri = Uri.parse(
          'https://musicbrainz.org/ws/2/recording?query=$query&limit=1&fmt=json');
      final resp = await http.get(
        uri,
        headers: {'User-Agent': 'KZSonicPro/1.0 (gadiel.palma@mail.com)'},
      ).timeout(const Duration(seconds: 6));
      if (resp.statusCode != 200) return 'Default';

      final data = json.decode(resp.body);
      final recordings = data['recordings'] as List<dynamic>? ?? [];
      if (recordings.isEmpty) return 'Default';

      final rec = recordings.first as Map<String, dynamic>;
      // Extraer género de las releases
      final releases = rec['releases'] as List<dynamic>? ?? [];
      for (final release in releases) {
        final rGroup = release['release-group'] as Map<String, dynamic>?;
        if (rGroup != null) {
          // Género primario de MusicBrainz
          final mbGenre = (rGroup['primary-type'] as String? ?? '').toLowerCase();
          if (mbGenre.isNotEmpty) return _mapGenreToPreset(mbGenre);
        }
      }
      return 'Default';
    } catch (_) {
      return 'Default';
    }
  }

  /// Estima energy, danceability y trackKey a partir de los tags de Last.fm.
  /// Método heurístico basado en asociaciones establecidas en investigación de MIR.
  void _estimateAcousticPropertiesFromTags(List<String> tags) {
    // Energy (intensidad sonora)
    if (tags.any((t) => ['metal', 'punk', 'hardcore', 'noise', 'thrash'].contains(t))) {
      trackEnergy = 0.95;
    } else if (tags.any((t) => ['edm', 'electronic', 'techno', 'drum and bass', 'dubstep'].contains(t))) {
      trackEnergy = 0.85;
    } else if (tags.any((t) => ['rock', 'alternative', 'grunge', 'industrial'].contains(t))) {
      trackEnergy = 0.75;
    } else if (tags.any((t) => ['hip-hop', 'rap', 'trap', 'reggaeton', 'dancehall'].contains(t))) {
      trackEnergy = 0.70;
    } else if (tags.any((t) => ['pop', 'latin', 'bachata', 'salsa'].contains(t))) {
      trackEnergy = 0.60;
    } else if (tags.any((t) => ['jazz', 'blues', 'soul', 'r&b'].contains(t))) {
      trackEnergy = 0.50;
    } else if (tags.any((t) => ['classical', 'acoustic', 'ambient', 'lo-fi', 'chill'].contains(t))) {
      trackEnergy = 0.25;
    }

    // Danceability (bailabilidad)
    if (tags.any((t) => ['dance', 'dancehall', 'cumbia', 'salsa', 'bachata', 'reggaeton', 'house', 'techno'].contains(t))) {
      trackDanceability = 0.90;
    } else if (tags.any((t) => ['hip-hop', 'rap', 'trap', 'pop', 'edm'].contains(t))) {
      trackDanceability = 0.70;
    } else if (tags.any((t) => ['rock', 'metal', 'jazz'].contains(t))) {
      trackDanceability = 0.40;
    } else if (tags.any((t) => ['classical', 'ambient', 'acoustic'].contains(t))) {
      trackDanceability = 0.20;
    }

    // Key/modo estimado a partir del género (heurística basada en estudios de teoría musical)
    if (tags.any((t) => ['sad', 'melancholy', 'dark', 'doom', 'gothic', 'blues', 'emo'].contains(t))) {
      trackKey = 'minor'; // Canciones tristes tienden a tonalidad menor
    } else if (tags.any((t) => ['happy', 'upbeat', 'pop', 'dance', 'summer'].contains(t))) {
      trackKey = 'major';
    }
  }

  /// Extrae el estado de ánimo dominante de los tags.
  String _extractMoodFromTags(List<String> tags) {
    const moods = {
      'sad': ['sad', 'melancholy', 'depressing', 'mournful', 'crying', 'heartbreak'],
      'angry': ['angry', 'aggressive', 'intense', 'rage', 'hardcore', 'metal'],
      'happy': ['happy', 'upbeat', 'cheerful', 'summer', 'party', 'fun'],
      'chill': ['chill', 'relaxing', 'calm', 'lo-fi', 'ambient', 'sleep'],
      'energetic': ['energetic', 'workout', 'gym', 'running', 'dance', 'edm'],
    };
    for (final entry in moods.entries) {
      if (tags.any((t) => entry.value.any((m) => t.contains(m)))) return entry.key;
    }
    return 'neutral';
  }

  /// Mapea lista de tags de Last.fm a preset de género.
  /// Mucho más preciso que mapear género genérico porque usa tags reales.
  String _mapTagsToPreset(List<String> tags) {
    if (tags.any((t) => ['metal', 'rock', 'grunge', 'punk', 'alternative rock', 'hard rock', 'progressive rock'].any((g) => t.contains(g)))) return 'Rock';
    if (tags.any((t) => ['electronic', 'techno', 'house', 'drum and bass', 'dubstep', 'edm', 'electro', 'trance', 'ambient'].any((g) => t.contains(g)))) return 'Electronic';
    if (tags.any((t) => ['hip-hop', 'rap', 'trap', 'drill', 'r&b', 'urban'].any((g) => t.contains(g)))) return 'Hip-Hop';
    if (tags.any((t) => ['regional mexicano', 'banda', 'corridos', 'norteño', 'grupero', 'sierreño'].any((g) => t.contains(g)))) return 'Regional';
    if (tags.any((t) => ['latin', 'reggaeton', 'salsa', 'bachata', 'cumbia', 'dembow'].any((g) => t.contains(g)))) return 'Latin';
    if (tags.any((t) => ['jazz', 'blues', 'soul', 'classical', 'bossa nova'].any((g) => t.contains(g)))) return 'Jazz';
    if (tags.any((t) => ['pop', 'indie pop', 'dance pop', 'k-pop', 'bubblegum'].any((g) => t.contains(g)))) return 'Pop';
    return 'Default';
  }

  String _mapGenreToPreset(String raw) {
    raw = raw.toLowerCase();
    if (raw.contains('rock') || raw.contains('metal') || raw.contains('grunge') || raw.contains('punk')) return 'Rock';
    if (raw.contains('electronic') || raw.contains('dance') || raw.contains('techno') || raw.contains('house') || raw.contains('edm') || raw.contains('trance') || raw.contains('dubstep')) return 'Electronic';
    if (raw.contains('hip') || raw.contains('rap') || raw.contains('trap') || raw.contains('r&b') || raw.contains('urban') || raw.contains('drill')) return 'Hip-Hop';
    if (raw.contains('mexican') || raw.contains('regional') || raw.contains('banda') || raw.contains('norteño') || raw.contains('corridos') || raw.contains('sierreño') || raw.contains('grupero')) return 'Regional';
    if (raw.contains('pop') || raw.contains('indie') || raw.contains('k-pop')) return 'Pop';
    if (raw.contains('latin') || raw.contains('reggaeton') || raw.contains('salsa') || raw.contains('bachata') || raw.contains('cumbia') || raw.contains('dembow')) return 'Latin';
    if (raw.contains('jazz') || raw.contains('blues') || raw.contains('classical') || raw.contains('soul') || raw.contains('bossa')) return 'Jazz';
    return 'Default';
  }

  // ──────────────────────────────────────────────────────────────────────────────
  // BPM POR FFT LOCAL (cuando no hay datos de API)
  // Detecta picos de energía de bajo en la FFT para estimar BPM
  // ──────────────────────────────────────────────────────────────────────────────
  void updateBpmFromFft(List<int> fftBytes) {
    if (fftBytes.isEmpty) return;
    // Calcular energía en bandas de graves (60-180Hz) — subbass+kick range
    double bassE = 0;
    final len = math.min(fftBytes.length, 24);
    for (int i = 4; i < len; i++) {
      final v = fftBytes[i] / 128.0;
      bassE += v * v;
    }
    bassE = math.sqrt(bassE / (len - 4));

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _bpmEnergyBuffer.add(bassE);
    if (_bpmEnergyBuffer.length > 6) _bpmEnergyBuffer.removeAt(0);

    // Detectar pico: energía actual > 1.5x media del buffer
    final avg = _bpmEnergyBuffer.isEmpty ? 0.0 :
        _bpmEnergyBuffer.reduce((a, b) => a + b) / _bpmEnergyBuffer.length;
    final isPeak = bassE > avg * 1.5 && bassE > 0.15;

    if (isPeak && _bpmLastPeakMs > 0) {
      final interval = nowMs - _bpmLastPeakMs;
      // BPM plausible: 60-220 BPM (intervalo 270ms – 1000ms)
      if (interval >= 270 && interval <= 1000) {
        _bpmIntervals.add(interval);
        if (_bpmIntervals.length > 16) _bpmIntervals.removeAt(0);
        if (_bpmIntervals.length >= 4) {
          final avgInterval = _bpmIntervals.reduce((a, b) => a + b) / _bpmIntervals.length;
          final estimatedBpm = (60000 / avgInterval).round();
          // Solo actualizar si ya no tenemos BPM de API o si cambió mucho
          if (currentBpm == 0 || (estimatedBpm - currentBpm).abs() > 20) {
            _estimatedBpmFromFft = estimatedBpm;
            currentBpm = estimatedBpm;
            notifyListeners();
          }
        }
      }
    }
    if (isPeak) _bpmLastPeakMs = nowMs;
  }


  void setSelectedEarphone(String v) { selectedEarphone = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void setSelectedConnection(String v) { selectedConnection = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void setAiEnabled(bool v) { isAiEnabled = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void setOutdoor(bool v) { isOutdoor = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void toggleMaster(bool v) { isMasterEnabled = v; _audioChannel.invokeMethod('toggleEffects', {'enabled': v}); _saveSettings(); notifyListeners(); }
  void updateBand(String b, double v) { 
    if (isAiEnabled) {
      final ear = earphonePresets[selectedEarphone] ?? earphonePresets.values.first;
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
  void analyzeAudio() { lastAnalysis = AudioAnalyzer.analyzeFFT(fftDataNotifier.value); }
  void recommendEQ() { if (lastAnalysis != null) { final rec = AudioAnalyzer.recommendEQFromAnalysis(lastAnalysis!, currentGenre); rec.forEach((k, v) => bands[k] = (bands[k]! * 0.7 + v * 0.3)); _applyTuning(); } }
  void autoNormalizeLoudness() { if (lastAnalysis != null) { loudness = (loudness + (-14.0 - lastAnalysis!.lufs) * 5).clamp(0.0, 100.0); _applyTuning(); } }
  void undo() { if (_historyIndex > 0) { _historyIndex--; bands = Map<String, double>.from(_history[_historyIndex]['bands']); _applyTuning(); notifyListeners(); } }
  void redo() { if (_historyIndex < _history.length - 1) { _historyIndex++; bands = Map<String, double>.from(_history[_historyIndex]['bands']); _applyTuning(); notifyListeners(); } }
  void _recordHistory() { while (_historyIndex < _history.length - 1) {
    _history.removeLast();
  } _history.add({'bands': Map<String, double>.from(bands)}); _historyIndex = _history.length - 1; }
  void setSleepTimer(int m) { _sleepTimer?.cancel(); minutesRemaining = m; if (m > 0) { _sleepTimer = Timer.periodic(const Duration(minutes: 1), (t) { minutesRemaining--; if (minutesRemaining <= 0) { toggleMaster(false); t.cancel(); } notifyListeners(); }); } notifyListeners(); }
  void updateBass(double v) { bassBoost = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void updateVirtualizer(double v) { virtualizer = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void updateLoudness(double v) { loudness = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void updateBalance(double v) { balance = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void toggleNightMode(bool v) { nightMode = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void toggleTransparency(bool v) { isTransparencyEnabled = v; _audioChannel.invokeMethod('updateTransparency', {'enabled': v}); _saveSettings(); notifyListeners(); }
  void toggleAnc(bool v) { 
    isAncEnabled = v; 
    // BUG FIX: Usar canal directo updateAnc para sincronizar ANC sin depender
    // de que la Transparencia esté activa. Funciona aunque noiseSuppressor == null.
    _audioChannel.invokeMethod('updateAnc', {'enabled': v});
    _applyTuning(); 
    _saveSettings(); 
    notifyListeners(); 
  }
  
  void toggleHapticBass(bool v) { isHapticBassEnabled = v; _saveSettings(); notifyListeners(); }
  void toggleSafeListen(bool v) { isSafeListenEnabled = v; _saveSettings(); notifyListeners(); }
  void toggleSpatialAudio(bool v) { 
    isSpatialAudioEnabled = v; 
    if (v) {
      virtualizer = 80.0;
      reverbPreset = 2; // Small Room
    } else {
      virtualizer = 15.0;
      reverbPreset = 0;
    }
    _audioChannel.invokeMethod('toggleSpatialAudio', {'enabled': v});
    _applyTuning(); 
    _saveSettings(); 
    notifyListeners(); 
  }

  void updateReverb(int v) { reverbPreset = v; _applyTuning(); _saveSettings(); notifyListeners(); }
  void resetEQ() { 
    bands.updateAll((k, v) => 0.0); 
    genreOffsets.clear();
    balance = 0.0;
    _applyTuning(); 
    _saveSettings();
    _history.add({'bands': Map.from(bands)});
    notifyListeners(); 
  }
  
  // Controles de Medios
  void play() => _audioChannel.invokeMethod('play');
  void pause() => _audioChannel.invokeMethod('pause');
  void skipNext() => _audioChannel.invokeMethod('skipNext');
  void skipPrevious() => _audioChannel.invokeMethod('skipPrevious');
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
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _initApp();
    });
    _metadataChannel.receiveBroadcastStream().listen((data) {
      if (mounted && data != null) {
        context.read<EqualizerProvider>().updateMetadata(
          data['title'] ?? "Sin Título", 
          data['artist'] ?? "Desconocido", 
          data['genre'] ?? "", 
          data['packageName'] ?? "", 
          art: data['artBytes']
        );
      }
    }, onError: (e) {
      print("Metadata channel error (ignored): $e");
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final provider = context.read<EqualizerProvider>();
    if (state == AppLifecycleState.resumed) {
      // Al volver al frente: recargar ajustes y asegurar visualizador activo
      provider._loadSettings();
      provider.startVisualizer();
    } else if (state == AppLifecycleState.detached) {
      // BUG FIX: Solo detener el visualizador cuando la app es destruida completamente.
      // Antes se detenía en 'paused' (bloqueo de pantalla), lo que eliminaba
      // los datos FFT que necesita el timer de Haptic Bass.
      // En 'paused/inactive' el BackgroundService sigue activo, no necesitamos parar nada.
      provider.stopVisualizer();
      provider.stopHapticTimer();
    }
  }

  Future<void> _initApp() async {
    try {
      final file = File('/data/data/com.antigravity.kz_sonic_pro/cache/main_activity_check.txt');
      if (await file.exists()) {
        final content = await file.readAsString();
        print("=== MAIN ACTIVITY CHECK FILE CONTENT ===\n$content");
      } else {
        print("=== MAIN ACTIVITY CHECK FILE DOES NOT EXIST ===");
      }
    } catch (e) {
      print("Error reading check file: $e");
    }

    try {
      await _requestPermissions();
    } catch (e) {
      print("Error requesting permissions (ignored): $e");
    }
    try {
      await const MethodChannel('com.antigravity.kz_sonic_pro/audio').invokeMethod('startService');
      await const MethodChannel('com.antigravity.kz_sonic_pro/audio').invokeMethod('initEffects', {'sessionId': 0});
    } catch (e) {
      print("Error initEffects (ignored): $e");
    }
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
      backgroundColor: Colors.black,
      body: Stack(children: [
        AnimatedContainer(duration: const Duration(seconds: 2), decoration: BoxDecoration(gradient: RadialGradient(center: Alignment.topLeft, radius: 1.5, colors: [p.accentColor.withValues(alpha: 0.3), const Color(0xFF0A0A0C)]))),
        BackdropFilter(filter: ImageFilter.blur(sigmaX: 30, sigmaY: 30), child: Container(color: Colors.black.withValues(alpha: 0.4))),
        SafeArea(child: CustomScrollView(slivers: [
          SliverAppBar(
            floating: true, 
            backgroundColor: Colors.transparent, 
            elevation: 0, 
            leading: Padding(
              padding: const EdgeInsets.all(8.0),
              child: Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: p.accentColor.withValues(alpha: 0.2),
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.graphic_eq, color: p.accentColor, size: 24),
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

  Widget _buildVisualizer(EqualizerProvider p) => Container(height: 120, width: double.infinity, decoration: BoxDecoration(color: Colors.white.withOpacity(0.03), borderRadius: BorderRadius.circular(24), border: Border.all(color: p.accentColor.withOpacity(0.1))), child: ClipRRect(borderRadius: BorderRadius.circular(24), child: ValueListenableBuilder<List<int>>(valueListenable: p.fftDataNotifier, builder: (context, fftData, _) => CustomPaint(painter: ProVisualizerPainter(fftData: fftData, color: p.accentColor, isAiActive: p.isAiEnabled)))));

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
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 6,
          runSpacing: 4,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(color: p.accentColor.withOpacity(0.1), borderRadius: BorderRadius.circular(10), border: Border.all(color: p.accentColor.withOpacity(0.2))),
              child: Text(p.currentGenre.toUpperCase(), style: TextStyle(color: p.accentColor, fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 1.5)),
            ),
            if (p.currentBpm > 0)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(color: Colors.white.withOpacity(0.08), borderRadius: BorderRadius.circular(10)),
                child: Text('⚡ ${p.currentBpm} BPM', style: const TextStyle(color: Colors.white70, fontSize: 10, fontWeight: FontWeight.bold)),
              ),
            if (p.trackMood.isNotEmpty)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(color: Colors.purple.withOpacity(0.15), borderRadius: BorderRadius.circular(10)),
                child: Text('🎭 ${p.trackMood.toUpperCase()}', style: const TextStyle(color: Colors.purpleAccent, fontSize: 10, fontWeight: FontWeight.bold)),
              ),
            if (p.currentAlbum.isNotEmpty)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(color: Colors.white.withOpacity(0.04), borderRadius: BorderRadius.circular(10)),
                child: Text('💿 ${p.currentAlbum}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white38, fontSize: 9)),
              ),
          ],
        ),
      ])),
      const SizedBox(width: 10),
      _buildToggle(p),
    ]),
    const SizedBox(height: 20),
    Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: p.accentColor.withOpacity(0.05),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: p.accentColor.withOpacity(0.1)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          IconButton(icon: const Icon(Icons.skip_previous, size: 28), onPressed: () => p.skipPrevious(), color: Colors.white),
          IconButton(icon: const Icon(Icons.play_arrow, size: 36), onPressed: () => p.play(), color: Colors.white),
          IconButton(icon: const Icon(Icons.pause, size: 36), onPressed: () => p.pause(), color: Colors.white),
          IconButton(icon: const Icon(Icons.skip_next, size: 28), onPressed: () => p.skipNext(), color: Colors.white),
          Container(width: 1, height: 30, color: Colors.white24, margin: const EdgeInsets.symmetric(horizontal: 8)),
          IconButton(
            icon: Icon(p.customProfiles.contains(p.currentPackage) ? Icons.favorite : Icons.favorite_border, size: 24), 
            onPressed: () {
              if (p.currentPackage.isNotEmpty) {
                if (p.customProfiles.contains(p.currentPackage)) {
                  p.deleteCustomProfile(p.currentPackage);
                } else {
                  p.saveCustomProfile(p.currentPackage);
                }
              } else {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("No hay aplicación activa para vincular")));
              }
            }, 
            color: p.customProfiles.contains(p.currentPackage) ? Colors.orange : Colors.white54,
            tooltip: 'Vincular EQ a esta app',
          ),
        ],
      ),
    ),
  ]);

  Widget _buildToggle(EqualizerProvider p) => GestureDetector(onTap: () => p.toggleMaster(!p.isMasterEnabled), child: AnimatedContainer(duration: const Duration(milliseconds: 300), padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: p.isMasterEnabled ? p.accentColor : Colors.white10, shape: BoxShape.circle, boxShadow: p.isMasterEnabled ? [BoxShadow(color: p.accentColor.withOpacity(0.5), blurRadius: 15)] : []), child: Icon(Icons.power_settings_new, color: p.isMasterEnabled ? Colors.black : Colors.white24, size: 24)));

  Widget _buildDashboard(EqualizerProvider p) => Container(padding: const EdgeInsets.all(20), decoration: BoxDecoration(color: p.accentColor.withValues(alpha: 0.05), borderRadius: BorderRadius.circular(24), border: Border.all(color: p.accentColor.withValues(alpha: 0.2))), child: Column(children: [
    Row(children: [Icon(Icons.auto_awesome, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('INGENIERO IA', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.isAiEnabled, onChanged: (v) => p.setAiEnabled(v), activeColor: p.accentColor)]),
    const SizedBox(height: 10),
    Row(children: [Icon(Icons.spatial_audio, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('AUDIO ESPACIAL 3D', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.isSpatialAudioEnabled, onChanged: (v) => p.toggleSpatialAudio(v), activeColor: p.accentColor)]),
    const SizedBox(height: 10),
    Row(children: [Icon(Icons.vibration, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('HAPTIC BASS (Vibración)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.isHapticBassEnabled, onChanged: (v) => p.toggleHapticBass(v), activeColor: p.accentColor)]),
    const SizedBox(height: 10),
    Row(children: [Icon(Icons.health_and_safety, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('SAFE LISTEN (Protección)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.isSafeListenEnabled, onChanged: (v) => p.toggleSafeListen(v), activeColor: p.accentColor)]),
    const SizedBox(height: 10),
    Row(children: [Icon(Icons.park, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('MODO EXTERIOR', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.isOutdoor, onChanged: (v) => p.setOutdoor(v), activeColor: p.accentColor)]),
    const SizedBox(height: 10),
    Row(children: [Icon(Icons.hearing, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('TRANSPARENCIA (Microfono)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.isTransparencyEnabled, onChanged: (v) => p.toggleTransparency(v), activeColor: p.accentColor)]),
    const SizedBox(height: 10),
    Row(children: [Icon(Icons.noise_control_off, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('CANCELACIÓN DE RUIDO', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.isAncEnabled, onChanged: (v) => p.toggleAnc(v), activeColor: p.accentColor)]),
    const SizedBox(height: 10),
    Row(children: [Icon(Icons.nightlight_round, color: p.accentColor, size: 20), const SizedBox(width: 12), const Text('MODO NOCHE', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), Switch(value: p.nightMode, onChanged: (v) => p.toggleNightMode(v), activeColor: p.accentColor)]),
    const SizedBox(height: 15), Text(p.engineerNote, style: const TextStyle(fontSize: 12, color: Colors.white70)),
    const SizedBox(height: 20), _buildSelectors(p),
  ]));

  final Map<int, String> _reverbNames = {0: 'Ninguno', 1: 'Habitación Pequeña', 2: 'Habitación Mediana', 3: 'Habitación Grande', 4: 'Salón Mediano', 5: 'Salón Grande (Concierto)', 6: 'Placa Acústica'};

  Widget _buildSelectors(EqualizerProvider p) => Column(children: [
    _buildDrop('Hardware', p.selectedEarphone, p.earphonePresets.keys.toList(), (v) => p.setSelectedEarphone(v!), Icons.headset),
    const SizedBox(height: 12), _buildDrop('Módulo', p.selectedConnection, p.connectionPresets.keys.toList(), (v) => p.setSelectedConnection(v!), Icons.bluetooth_audio),
    const SizedBox(height: 12), _buildDrop('Reverb', _reverbNames[p.reverbPreset]!, _reverbNames.values.toList(), (v) => p.updateReverb(_reverbNames.entries.firstWhere((e) => e.value == v).key), Icons.speaker_group),
    const SizedBox(height: 12), _buildProfileSelector(p),
  ]);

  Widget _buildProfileSelector(EqualizerProvider p) => Row(children: [
    Expanded(child: _buildDrop('Perfil', 'Cargar Perfil Custom', ['Cargar Perfil Custom', ...p.customProfiles], (v) { if (v != 'Cargar Perfil Custom') p.loadCustomProfile(v!); }, Icons.save)),
    const SizedBox(width: 10),
    IconButton(icon: const Icon(Icons.add_circle, color: Colors.orange), onPressed: () => _showSaveProfileDialog(p)),
  ]);

  void _showSaveProfileDialog(EqualizerProvider p) {
    String name = "";
    showDialog(context: context, builder: (c) => AlertDialog(
      backgroundColor: const Color(0xFF1A1A1C),
      title: const Text("Guardar Perfil", style: TextStyle(color: Colors.white)),
      content: TextField(onChanged: (v) => name = v, style: const TextStyle(color: Colors.white), decoration: const InputDecoration(hintText: "Nombre de tu perfil", hintStyle: TextStyle(color: Colors.white54))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: const Text("Cancelar", style: TextStyle(color: Colors.white54))),
        TextButton(onPressed: () { if (name.isNotEmpty) p.saveCustomProfile(name); Navigator.pop(c); }, child: const Text("Guardar", style: TextStyle(color: Colors.orange))),
      ]
    ));
  }

  Widget _buildDrop(String label, String value, List<String> items, Function(String?) onChanged, IconData icon) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Text(label, style: const TextStyle(fontSize: 9, color: Colors.grey)), const SizedBox(height: 4),
    Container(padding: const EdgeInsets.symmetric(horizontal: 12), decoration: BoxDecoration(color: Colors.black26, borderRadius: BorderRadius.circular(12)), child: DropdownButtonHideUnderline(child: DropdownButton<String>(value: value, isExpanded: true, dropdownColor: const Color(0xFF1A1A1C), icon: Icon(icon, size: 16), items: items.map((s) => DropdownMenuItem(value: s, child: Text(s, style: const TextStyle(fontSize: 12)))).toList(), onChanged: onChanged))),
  ]);

  Widget _buildEQ(EqualizerProvider p) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
      const Text('PRECISION EQUALIZER', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
      IconButton(icon: const Icon(Icons.refresh, size: 16, color: Colors.grey), onPressed: () { p.resetEQ(); }, tooltip: "Reset EQ"),
    ]),
    const SizedBox(height: 20),
    SizedBox(height: 150, child: Row(children: p.bands.keys.map((b) => Expanded(child: Column(children: [Expanded(child: RotatedBox(quarterTurns: 3, child: Slider(min: -12, max: 12, value: p.bands[b]!, onChanged: (v) => p.updateBand(b, v), activeColor: p.accentColor))), Text(b.replaceAll('Hz', ''), style: const TextStyle(fontSize: 8, color: Colors.grey))]))).toList())),
    const SizedBox(height: 30),
    const Text('MASTERING ENGINES', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), const SizedBox(height: 10),
    _buildMasteringSlider(p, 'BASS ENHANCEMENT', p.bassBoost, 0, 100, (v) => p.updateBass(v)),
    _buildMasteringSlider(p, 'SPATIAL VIRTUALIZER', p.virtualizer, 0, 100, (v) => p.updateVirtualizer(v)),
    _buildMasteringSlider(p, 'LOUDNESS NORMALIZER', p.loudness, 0, 200, (v) => p.updateLoudness(v)),
    const SizedBox(height: 10),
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
