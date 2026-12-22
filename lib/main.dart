import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/foundation.dart';
// Moving to package:material_ui is a separate change.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_midi_command/flutter_midi_command.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'app_version.dart';
import 'band_sync.dart';
import 'band_sync_icon.dart';
import 'band_sync_icon_view.dart';
import 'band_sync_protocol.dart';
import 'band_sync_screen.dart';
import 'listening_window.dart';
import 'playlist.dart';
import 'playlist_text.dart';
import 'show_draft.dart';
import 'tap_tempo.dart';
import 'tempo_detector.dart';
import 'tempo_display_gate.dart';
import 'tempo_drift.dart';
import 'tempo_lock.dart';

void main() {
  runApp(const BethApp());
}

/// What the main screen is doing: playing a setlist, free-running (no song
/// target), or building a show (capturing tempos into a new playlist).
enum _ScreenMode { setlist, freeRunning, show }

class BethApp extends StatelessWidget {
  const BethApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Beth',
      theme: ThemeData(
        brightness: Brightness.dark,
        primarySwatch: Colors.teal,
        useMaterial3: true,
        // Snackbars: a floating, rounded card in the app's indigo with the
        // lavender accent, instead of the default light-grey bar.
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          backgroundColor: const Color(0xFF2B2466),
          contentTextStyle: const TextStyle(color: Colors.white, fontSize: 14),
          actionTextColor: const Color(0xFFCFBCFF),
          elevation: 6,
          insetPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: Color(0x33CFBCFF)),
          ),
        ),
      ),
      home: const MetronomeScreen(),
    );
  }
}

class MetronomeScreen extends StatefulWidget {
  const MetronomeScreen({super.key});

  @override
  State<MetronomeScreen> createState() => _MetronomeScreenState();
}

class _MetronomeScreenState extends State<MetronomeScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  // Playlist State
  List<Playlist> _playlists = defaultPlaylists();
  int _currentPlaylistIndex = 0;
  int _currentSetlistIndex = 0;
  bool _isLoadingPlaylists = true;

  // Visual Metronome
  late AnimationController _metronomeController;
  late Animation<double> _pulseAnimation;
  bool _isMetronomePlaying = false;

  // Audio Recording & BPM Detection
  final AudioRecorder _audioRecorder = AudioRecorder();
  StreamSubscription<Uint8List>? _audioStreamSub;
  bool _isRecording = false;

  // Chart Data
  final List<FlSpot> _bpmHistory = [];
  // How long readings stay on the graph before expiring. Default is about
  // one song.
  static const List<int> _historyMinuteOptions = [1, 2, 3, 4, 5, 8, 10];
  int _historyMinutes = 4;
  double get _historyWindowSeconds => _historyMinutes * 60.0;
  int _timeCounterMs = 0;
  Timer? _chartTimer;
  double _currentCalculatedBpm = 0;

  // Tempo detection
  static const int _sampleRate = 44100;
  // When the readout shows a BPM instead of "Listening…" (user settings).
  final TempoDisplayGate _displayGate = TempoDisplayGate();
  // Tighter octave prior: the current song's BPM tells us whether the band
  // is at 60 or 120, so lean on it for the half/double-time choice.
  final TempoDetector _tempoDetector =
      TempoDetector(sampleRate: _sampleRate, priorOctaveWidth: 0.6);
  double _detectionConfidence = 0;
  // Debug aid: the confidence pill on the graph (off by default).
  bool _showConfidenceMeter = false;
  // Count-in: the metronome auto-starts on a new song and pauses itself
  // once the band's detected tempo locks onto the song's marking.
  final TempoLock _tempoLock = TempoLock();
  // After the lock, the metronome keeps going this long before it stops,
  // so the band gets a few more clicks once they're on tempo.
  static const Duration _runOnAfterLock = Duration(seconds: 3);
  Timer? _lockStopTimer;
  // How far the heard tempo is from the song's target (null = no reading).
  final TempoDriftTracker _driftTracker = TempoDriftTracker();
  // Free-running mode: no song target; the detector leans toward the most
  // common tempos and the graph fills the screen.
  _ScreenMode _mode = _ScreenMode.setlist;
  static const double _commonTempoBpm = 120;
  static const RangeValues _commonTempoRange = RangeValues(80, 160);
  // Show creation mode: listen wide, since any song might come next.
  static const RangeValues _showTempoRange = RangeValues(80, 160);
  ShowDraft _showDraft = ShowDraft();
  // Half/double-time scale for the free-running readout.
  ShowScale _freeScale = ShowScale.normal;
  // BPM last tapped in free-running mode: the detector listens in its octave
  // and the readout folds into it (like the working BPM in show mode).
  double? _freeTapBpm;
  // The playlist the show is being built into (null outside the mode).
  Playlist? _showPlaylist;
  final TapTempo _tapTempo = TapTempo();
  final Stopwatch _tapClock = Stopwatch()..start();
  TempoDrift? _drift;
  // Preferred tempo range: picks between half/double-time readings.
  static const double _rangeLimitMin = 40;
  static const double _rangeLimitMax = 220;
  RangeValues _preferredRange = const RangeValues(90, 160);
  ListeningWindow _listeningWindow = ListeningWindow.normal;

  // Band sync: this phone can broadcast its song and tempo to bandmates.
  late final BandSyncLeader _bandLeader = BandSyncLeader(_bandSyncSnapshot);
  // The band's icon, kept from gig to gig (chosen at random on first lead).
  BandSyncIcon? _bandIcon;

  // This build's version (null until the platform answers).
  AppVersion? _appVersion;

  // MIDI
  final MidiCommand _midiCommand = MidiCommand();
  StreamSubscription<MidiPacket>? _midiSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _bandLeader.addListener(_onBandLeaderChanged);
    _loadPlaylists();
    _loadAppVersion();
    _setupMetronome();
    _setupMidi();
    _requestMicPermissionAndStart();

    _chartTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return;
      setState(() {
        _timeCounterMs += 1000;
        final seconds = _timeCounterMs / 1000.0;
        // A held reading expires even when no new estimate arrives.
        if (_currentCalculatedBpm > 0) {
          _currentCalculatedBpm = _displayGate.tick(DateTime.now());
        }
        if (_currentCalculatedBpm > 0) {
          _bpmHistory.add(FlSpot(seconds, _currentCalculatedBpm));
        } else {
          _bpmHistory.add(FlSpot.nullSpot);
        }

        _trimHistory();
      });
    });
  }

  Future<void> _loadPlaylists() async {
    final prefs = await SharedPreferences.getInstance();
    final String? playlistsJson = prefs.getString('playlists');

    final savedMin = prefs.getDouble('preferredMinBpm');
    final savedMax = prefs.getDouble('preferredMaxBpm');

    final savedIcon = prefs.getInt('bandIcon');
    if (savedIcon != null && BandSyncIcon(savedIcon).isValid) {
      _bandIcon = BandSyncIcon(savedIcon);
    }

    _showConfidenceMeter = prefs.getBool('showConfidenceMeter') ?? false;
    _displayGate
      ..showAbove = (prefs.getDouble('showConfidence') ??
              TempoDisplayGate.defaultShowAbove)
          .clamp(_showAboveMin, _showAboveMax)
      ..hysteresis = (prefs.getDouble('confidenceHysteresis') ??
              TempoDisplayGate.defaultHysteresis)
          .clamp(0.0, _hysteresisMax)
      ..holdSeconds = (prefs.getDouble('holdSeconds') ??
              TempoDisplayGate.defaultHoldSeconds)
          .clamp(0.0, _holdMax);

    final savedHistory = prefs.getInt('historyMinutes');
    if (savedHistory != null && _historyMinuteOptions.contains(savedHistory)) {
      _historyMinutes = savedHistory;
    }
    // The listening window replaced the min/max slider: carry the old
    // width over to the nearest preset.
    final savedWindow = prefs.getString('listeningWindow');
    _listeningWindow = ListeningWindow.values
            .where((w) => w.name == savedWindow)
            .firstOrNull ??
        (savedMin != null && savedMax != null
            ? ListeningWindow.fromRange(savedMin, savedMax)
            : ListeningWindow.normal);
    
    final saved = decodePlaylists(playlistsJson);
    if (saved != null) {
      setState(() => _playlists = saved);
    } else if (playlistsJson != null) {
      // Unreadable data: keep the defaults rather than crash.
      debugPrint('Could not read saved playlists; using defaults');
    }

    // Pick up where we left off (e.g. after the app was killed mid-set).
    final savedPlaylist = prefs.getInt('currentPlaylist') ?? 0;
    _currentPlaylistIndex = savedPlaylist.clamp(0, _playlists.length - 1);
    final songCount = _playlists[_currentPlaylistIndex].items.length;
    _currentSetlistIndex = songCount == 0
        ? 0
        : (prefs.getInt('currentSong') ?? 0).clamp(0, songCount - 1);
    
    setState(() {
      _isLoadingPlaylists = false;
      _updateMetronomeTempo();
    });
  }

  Future<void> _loadAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() {
        _appVersion = AppVersion.fromPlatform(info.version, info.buildNumber);
      });
    } catch (e) {
      debugPrint('No app version: $e');
    }
  }

  void _showAbout() {
    showAboutDialog(
      context: context,
      applicationName: 'Beth',
      applicationVersion: _appVersion?.label,
      applicationIcon: Image.asset('assets/branding/splash.png', width: 48),
      children: const [
        Text('Setlist metronome that listens to the band.'),
      ],
    );
  }

  static final Uri _feedbackUrl =
      Uri.parse('https://github.com/greenlava82/Beth/issues');

  Future<void> _openFeedback() async {
    final messenger = ScaffoldMessenger.of(context);
    bool opened = false;
    try {
      opened = await launchUrl(_feedbackUrl,
          mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('Feedback link failed: $e');
    }
    if (!opened) {
      messenger.showSnackBar(SnackBar(
          content: Text('Couldn\'t open $_feedbackUrl')));
    }
  }

  static final Uri _websiteUrl =
      Uri.parse('https://greenlava82.github.io/Beth/');
  static const String _androidAppId = 'com.greenlava82.beth';
  // Fill in once Beth has an App Store listing (it is TestFlight only for
  // now); until then "Rate this app" is hidden on iOS.
  static const String? _appStoreId = null;

  Future<void> _shareApp() async {
    final box = context.findRenderObject() as RenderBox?;
    await SharePlus.instance.share(ShareParams(
      subject: 'Beth, a live tempo app for bands',
      text: 'I use Beth on stage: it listens to the band and shows the '
          'tempo live against my setlist. Get it here: $_websiteUrl',
      sharePositionOrigin:
          box == null ? null : box.localToGlobal(Offset.zero) & box.size,
    ));
  }

  /// Store review page for this platform, or null where there is none.
  static (Uri, Uri?)? get _rateUrls {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return (
        Uri.parse('market://details?id=$_androidAppId'),
        Uri.parse(
            'https://play.google.com/store/apps/details?id=$_androidAppId'),
      );
    }
    if (defaultTargetPlatform == TargetPlatform.iOS && _appStoreId != null) {
      return (
        Uri.parse(
            'itms-apps://apps.apple.com/app/id$_appStoreId?action=write-review'),
        Uri.parse(
            'https://apps.apple.com/app/id$_appStoreId?action=write-review'),
      );
    }
    return null;
  }

  Future<void> _rateApp() async {
    final urls = _rateUrls;
    if (urls == null) return;
    final messenger = ScaffoldMessenger.of(context);
    for (final url in [urls.$1, ?urls.$2]) {
      try {
        if (await launchUrl(url, mode: LaunchMode.externalApplication)) {
          return;
        }
      } catch (e) {
        debugPrint('Rate link failed ($url): $e');
      }
    }
    messenger.showSnackBar(
        const SnackBar(content: Text('Couldn\'t open the store')));
  }

  /// Android back on the main screen: ask before leaving the app.
  Future<void> _confirmExit() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Leave Beth?'),
        content: const Text('Listening and the metronome will stop.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Stay'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Leave'),
          ),
        ],
      ),
    );
    if (leave == true) await SystemNavigator.pop();
  }

  Future<void> _savePlaylists() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('playlists', encodePlaylists(_playlists));
  }

  /// Centre the preferred range on [targetBpm] (on a log scale, i.e. by
  /// ratio) using the chosen listening window. Doesn't call setState —
  /// callers rebuild.
  void _centerPreferredRangeOn(double targetBpm) {
    final (lo, hi) = _listeningWindow.rangeAround(targetBpm,
        limitMin: _rangeLimitMin, limitMax: _rangeLimitMax);
    _preferredRange = RangeValues(lo, hi);
    _tempoDetector.setPreferredRange(lo, hi);
  }

  /// Expire readings older than the history window (one entry per second).
  void _trimHistory() {
    final excess = _bpmHistory.length - _historyWindowSeconds.round();
    if (excess > 0) _bpmHistory.removeRange(0, excess);
  }

  void _setHistoryMinutes(int minutes) {
    setState(() {
      _historyMinutes = minutes;
      _trimHistory();
    });
    SharedPreferences.getInstance()
        .then((prefs) => prefs.setInt('historyMinutes', minutes));
  }

  Widget _buildHistoryChip(BuildContext context) {
    return PopupMenuButton<int>(
      tooltip: 'How long readings stay on the graph',
      initialValue: _historyMinutes,
      onSelected: _setHistoryMinutes,
      itemBuilder: (context) => [
        for (final m in _historyMinuteOptions)
          PopupMenuItem(value: m, child: Text('Keep $m min')),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface.withAlpha(170),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.history, size: 14, color: Colors.grey[300]),
            const SizedBox(width: 4),
            Text(
              '$_historyMinutes min',
              style: TextStyle(color: Colors.grey[300], fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }

  static const double _showAboveMin = 0.05, _showAboveMax = 0.5;
  static const double _hysteresisMax = 0.2, _holdMax = 10;

  Future<void> _saveDisplaySettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('showConfidence', _displayGate.showAbove);
    await prefs.setDouble('confidenceHysteresis', _displayGate.hysteresis);
    await prefs.setDouble('holdSeconds', _displayGate.holdSeconds);
    await prefs.setBool('showConfidenceMeter', _showConfidenceMeter);
  }

  void _resetDetectionSettings(StateSetter setSheet) {
    setSheet(() {
      _displayGate.showAbove = TempoDisplayGate.defaultShowAbove;
      _displayGate.hysteresis = TempoDisplayGate.defaultHysteresis;
      _displayGate.holdSeconds = TempoDisplayGate.defaultHoldSeconds;
    });
    setState(() {});
    _saveDisplaySettings();
  }

  /// Sliders for when the readout shows a BPM and how long it holds it.
  /// Each label's tooltip (tap the label) explains the setting.
  Widget _buildDetectionSettings(BuildContext context, StateSetter setSheet) {
    final g = _displayGate;
    void change(void Function() f) {
      setSheet(f);
      // Re-evaluate the readout with the new settings.
      setState(() {});
      _saveDisplaySettings();
    }

    Widget slider(String title, String value, String help, double v,
            double min, double max, int divisions,
            ValueChanged<double> onChanged) =>
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Expanded(child: _helpLabel(context, title, help)),
              Text(value, style: Theme.of(context).textTheme.titleSmall),
            ]),
            SizedBox(
              height: 32,
              child: Slider(
                value: v.clamp(min, max),
                min: min,
                max: max,
                divisions: divisions,
                onChanged: (x) => change(() => onChanged(x)),
              ),
            ),
          ],
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        slider(
          'Show tempo at confidence',
          g.showAbove.toStringAsFixed(2),
          'Higher waits for a clearer beat before showing a BPM '
              'instead of "Listening…".',
          g.showAbove,
          _showAboveMin,
          _showAboveMax,
          9,
          (x) => g.showAbove = x,
        ),
        slider(
          'Hysteresis',
          g.hysteresis.toStringAsFixed(2),
          'Once showing, the tempo stays until confidence falls '
              '${g.hysteresis.toStringAsFixed(2)} below that '
              '(to ${g.hideBelow.toStringAsFixed(2)}).',
          g.hysteresis,
          0,
          _hysteresisMax,
          20,
          (x) => g.hysteresis = x,
        ),
        slider(
          'Hold before losing the tempo',
          '${g.holdSeconds.toStringAsFixed(1)} s',
          'After the beat goes weak or stops, keep showing the '
              'last tempo this long.',
          g.holdSeconds,
          0,
          _holdMax,
          20,
          (x) => g.holdSeconds = x,
        ),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: _helpLabel(
              context,
              'Show confidence on graph',
              'A live confidence readout along the bottom of the graph. '
                  'Handy for choosing the sliders above.'),
          value: _showConfidenceMeter,
          onChanged: (on) => change(() => _showConfidenceMeter = on),
        ),
      ],
    );
  }

  /// A label with an info icon; tapping either shows [help] as a tooltip.
  Widget _helpLabel(BuildContext context, String text, String help) {
    return Tooltip(
      message: help,
      triggerMode: TooltipTriggerMode.tap,
      showDuration: const Duration(seconds: 6),
      margin: const EdgeInsets.symmetric(horizontal: 24),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: Text(text)),
          const SizedBox(width: 6),
          Icon(Icons.info_outline, size: 14, color: Colors.grey[400]),
        ],
      ),
    );
  }

  Future<void> _saveListeningWindow() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('listeningWindow', _listeningWindow.name);
  }

  /// Choose how wide a window around each song's BPM the detector favours.
  Widget _buildListeningWindowSettings(
      BuildContext context, StateSetter setSheet) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<ListeningWindow>(
            showSelectedIcon: false,
            segments: [
              for (final w in ListeningWindow.values)
                ButtonSegment(
                    value: w, label: Text('${w.label} ${w.percent}')),
            ],
            selected: {_listeningWindow},
            onSelectionChanged: (s) {
              setSheet(() => _listeningWindow = s.first);
              setState(() {
                final playlist = _playlists[_currentPlaylistIndex];
                if (_mode == _ScreenMode.setlist &&
                    playlist.items.isNotEmpty) {
                  _centerPreferredRangeOn(
                      playlist.items[_currentSetlistIndex].bpm.toDouble());
                }
              });
              _saveListeningWindow();
            },
          ),
        ),
      ],
    );
  }

  /// Everything configurable, in one sheet: listening, tempo readout,
  /// backup/restore and About.
  void _showSettings() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) {
          final theme = Theme.of(context);
          Widget section(String title, {String? help, Widget? action}) =>
              Padding(
                padding: const EdgeInsets.only(top: 8, bottom: 4),
                child: SizedBox(
                  height: 36,
                  child: Row(children: [
                    DefaultTextStyle.merge(
                      style: theme.textTheme.titleSmall
                          ?.copyWith(color: theme.colorScheme.primary),
                      child: help == null
                          ? Text(title)
                          : _helpLabel(context, title, help),
                    ),
                    const Spacer(),
                    ?action,
                  ]),
                ),
              );
          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Settings', style: theme.textTheme.titleLarge),
                  section(
                    'Listening window',
                    help: 'How far either side of the song\'s BPM the '
                        'listener looks (shaded on the graph). Tight resists '
                        'octave mistakes; wide keeps tracking a band that '
                        'rushes or drags a lot.',
                  ),
                  _buildListeningWindowSettings(context, setSheet),
                  const Divider(height: 24),
                  section(
                    'Tempo readout',
                    action: TextButton(
                      onPressed: () => _resetDetectionSettings(setSheet),
                      child: const Text('Reset'),
                    ),
                  ),
                  _buildDetectionSettings(context, setSheet),
                  const Divider(height: 16),
                  section('Back up & restore'),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.save_alt),
                    title: const Text('Back up all playlists'),
                    subtitle: const Text('Save a file to the phone or Drive'),
                    onTap: () {
                      Navigator.pop(context);
                      _backUpPlaylists();
                    },
                  ),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.restore),
                    title: const Text('Restore from a file'),
                    subtitle: const Text(
                        'A backup, or a setlist shared as a file'),
                    onTap: () {
                      Navigator.pop(context);
                      _restoreFromFile();
                    },
                  ),
                  const Divider(height: 8),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.feedback_outlined),
                    title: const Text('Send feedback'),
                    subtitle: const Text('Report a bug or suggest an idea on GitHub'),
                    onTap: _openFeedback,
                  ),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.share_outlined),
                    title: const Text('Share this app'),
                    subtitle: const Text('Tell other musicians about Beth'),
                    onTap: () {
                      Navigator.pop(context);
                      _shareApp();
                    },
                  ),
                  if (_rateUrls != null)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.star_outline),
                      title: const Text('Rate this app'),
                      subtitle: Text(
                          defaultTargetPlatform == TargetPlatform.iOS
                              ? 'Leave a review on the App Store'
                              : 'Leave a review on Google Play'),
                      onTap: () {
                        Navigator.pop(context);
                        _rateApp();
                      },
                    ),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.info_outline),
                    title: const Text('About Beth'),
                    trailing: _appVersion == null
                        ? null
                        : Text(_appVersion!.label,
                            style: theme.textTheme.bodySmall),
                    onTap: _showAbout,
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _setupMetronome() {
    _metronomeController = AnimationController(vsync: this);
    _pulseAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _metronomeController,
        curve: Curves.easeOut,
      ),
    );
    _updateMetronomeTempo();
  }

  void _updateMetronomeTempo() {
    if (_playlists.isEmpty) return;
    
    // Another playlist was picked (or the show's was deleted): the show is over.
    if (_mode == _ScreenMode.show &&
        !identical(_playlists[_currentPlaylistIndex], _showPlaylist)) {
      _endShowMode();
    }
    if (_mode == _ScreenMode.show) {
      // Plays the working BPM, and only once the user presses play.
      final bpm = _showDraft.bpm;
      if (bpm == null) _isMetronomePlaying = false;
      _applyMetronomeBpm(bpm ?? 120);
      return;
    }

    final playlist = _playlists[_currentPlaylistIndex];
    if (playlist.items.isEmpty) {
      _metronomeController.stop();
      _metronomeController.reset();
      return;
    }
    
    // Bounds check in case playlist was edited
    if (_currentSetlistIndex >= playlist.items.length) {
      _currentSetlistIndex = 0;
    }

    final targetBpm = playlist.items[_currentSetlistIndex].bpm;
    if (_mode == _ScreenMode.setlist) {
      _tempoDetector.expectedBpm = targetBpm.toDouble();
      _centerPreferredRangeOn(targetBpm.toDouble());
    }
    _applyMetronomeBpm(targetBpm);
    _saveSetlistPosition();
  }

  void _applyMetronomeBpm(int bpm) {
    final msPerBeat = (60000 / bpm).round();
    _metronomeController.duration = Duration(milliseconds: msPerBeat);
    if (_isMetronomePlaying) {
      _metronomeController.repeat();
    } else {
      _metronomeController.stop();
      _metronomeController.reset();
    }
  }

  /// Remember the current playlist and song across restarts. Skipped while
  /// loading so the defaults don't overwrite the saved position.
  void _saveSetlistPosition() {
    if (_isLoadingPlaylists) return;
    final playlist = _currentPlaylistIndex, song = _currentSetlistIndex;
    SharedPreferences.getInstance().then((prefs) {
      prefs.setInt('currentPlaylist', playlist);
      prefs.setInt('currentSong', song);
    });
  }

  static const int _minSongBpm = 30;
  static const int _maxSongBpm = 300;

  /// Change a song's BPM, persist it, and retune the metronome / detector
  /// if it's the current song.
  void _setSongBpm(SetlistItem song, int bpm) {
    bpm = bpm.clamp(_minSongBpm, _maxSongBpm);
    if (bpm == song.bpm) return;
    setState(() {
      song.bpm = bpm;
      _updateMetronomeTempo();
    });
    final playlist = _playlists[_currentPlaylistIndex];
    final isCurrent = playlist.items.isNotEmpty &&
        identical(playlist.items[_currentSetlistIndex], song);
    // If we're still counting in, watch for the new target instead.
    if (isCurrent && _tempoLock.isArmed) _tempoLock.arm(bpm.toDouble());
    _savePlaylists();
  }

  void _nudgeCurrentSongBpm(int delta) {
    if (_mode == _ScreenMode.show) {
      setState(() {
        _showDraft.nudge(delta);
        _syncShowHint();
        _updateMetronomeTempo();
      });
      return;
    }
    final playlist = _playlists[_currentPlaylistIndex];
    if (playlist.items.isEmpty) return;
    final song = playlist.items[_currentSetlistIndex];
    _setSongBpm(song, song.bpm + delta);
  }

  /// Overwrite the current song's BPM with the tempo being heard.
  void _captureDetectedBpm() {
    final playlist = _playlists[_currentPlaylistIndex];
    if (playlist.items.isEmpty || _currentCalculatedBpm <= 0) return;
    final song = playlist.items[_currentSetlistIndex];
    final previous = song.bpm;
    final captured = _currentCalculatedBpm.round();
    _setSongBpm(song, captured);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text('Saved $captured BPM to "${song.name}" (was $previous)'),
        // A snackbar with an action stays up forever unless told otherwise.
        persist: false,
        duration: const Duration(seconds: 4),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () => _setSongBpm(song, previous),
        ),
      ));
  }

  bool _canNudge(Playlist playlist) => _mode == _ScreenMode.show
      ? _showDraft.bpm != null
      : playlist.items.isNotEmpty;

  Widget _buildNudgeColumn(Playlist playlist, List<int> deltas) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final d in deltas) ...[
          SizedBox(
            width: 56,
            height: 40,
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
              onPressed:
                  !_canNudge(playlist) ? null : () => _nudgeCurrentSongBpm(d),
              child: Text(
                d > 0 ? '+$d' : '−${-d}',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
          ),
          if (d != deltas.last) const SizedBox(height: 12),
        ],
      ],
    );
  }

  /// Cancel a pending post-lock stop (the user or a song change took over).
  void _cancelLockStop() {
    _lockStopTimer?.cancel();
    _lockStopTimer = null;
  }

  void _toggleMetronome() {
    _cancelLockStop();
    // Starting the metronome is a count-in, just like changing song: watch
    // for the band to lock onto the target and pause it then. Stopping it
    // cancels the watch.
    final target = _currentTargetBpm;
    if (!_isMetronomePlaying && target != null) {
      _tempoLock.arm(target);
    } else {
      _tempoLock.disarm();
    }
    setState(() {
      _isMetronomePlaying = !_isMetronomePlaying;
      _updateMetronomeTempo();
    });
  }

  /// Switch free-running mode on or off. On: stop the metronome and the
  /// count-in lock, drop the song target, and weight detection toward the
  /// most common tempos. Off: back to the current song's target and range.
  void _setFreeRunning(bool on) {
    if (on && _mode == _ScreenMode.show) _setShowMode(false);
    _cancelLockStop();
    setState(() {
      _mode = on ? _ScreenMode.freeRunning : _ScreenMode.setlist;
      _freeScale = ShowScale.normal;
      _freeTapBpm = null;
      _tapTempo.reset();
      _driftTracker.reset();
      _drift = null;
      if (on) {
        _tempoLock.disarm();
        _isMetronomePlaying = false;
        _tempoDetector.expectedBpm = _commonTempoBpm;
        _tempoDetector.setPreferredRange(
            _commonTempoRange.start, _commonTempoRange.end);
      }
      _updateMetronomeTempo();
    });
  }

  /// Enter or leave show creation mode. Entering starts a new, empty
  /// playlist for the show and listens wide with no target. Leaving keeps
  /// the playlist (unless nothing was added) and goes back to the setlist.
  void _setShowMode(bool on) {
    if (on == (_mode == _ScreenMode.show)) return;
    _cancelLockStop();
    if (on) {
      final playlist = Playlist(_uniquePlaylistName('New show'), []);
      setState(() {
        _playlists.add(playlist);
        _currentPlaylistIndex = _playlists.length - 1;
        _currentSetlistIndex = 0;
        _showPlaylist = playlist;
        _mode = _ScreenMode.show;
        _showDraft = ShowDraft(advance: _showDraft.advance);
        _tapTempo.reset();
        _tempoLock.disarm();
        _isMetronomePlaying = false;
        _driftTracker.reset();
        _drift = null;
        _tempoDetector.expectedBpm = null;
        _tempoDetector.setPreferredRange(
            _showTempoRange.start, _showTempoRange.end);
        _updateMetronomeTempo();
      });
      _savePlaylists();
      return;
    }
    final playlist = _showPlaylist;
    setState(_endShowMode);
    if (playlist != null && playlist.items.isEmpty && _playlists.length > 1) {
      _changePlaylists(() => _playlists.remove(playlist));
    } else {
      setState(_updateMetronomeTempo);
    }
  }

  /// Drop show state and go back to setlist mode. Doesn't call setState.
  void _endShowMode() {
    _mode = _ScreenMode.setlist;
    _showPlaylist = null;
    _showDraft.resetWorking();
    _tapTempo.reset();
    _isMetronomePlaying = false;
    _currentSetlistIndex = 0;
  }

  /// Free-running tap tempo: the tapped BPM becomes the octave anchor.
  void _freeTap() {
    final bpm = _tapTempo.tap(_tapClock.elapsed);
    if (bpm == null) return;
    setState(() {
      _freeTapBpm = ShowDraft.clampBpm(bpm).toDouble();
      _tempoDetector.expectedBpm = _freeTapBpm;
    });
  }

  /// Point the detector at the working BPM so it listens in the octave the
  /// user chose (null before any capture, tap or nudge: no bias).
  void _syncShowHint() => _tempoDetector.expectedBpm = _showDraft.anchor;

  /// Set the working BPM from the heard tempo (scaled).
  void _showCapture() {
    if (_currentCalculatedBpm <= 0) return;
    setState(() {
      _showDraft.capture(_currentCalculatedBpm);
      _syncShowHint();
      _updateMetronomeTempo();
    });
  }

  void _showTap() {
    final bpm = _tapTempo.tap(_tapClock.elapsed);
    if (bpm == null) return;
    setState(() {
      _showDraft.setBpm(bpm);
      _syncShowHint();
      _updateMetronomeTempo();
    });
  }

  /// Rename the show being built (tap its name in the app bar).
  Future<void> _renameShowPlaylist() async {
    final playlist = _showPlaylist;
    if (playlist == null) return;
    final controller = TextEditingController(text: playlist.name);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename show'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(labelText: 'Show name'),
          onSubmitted: (v) => Navigator.pop(context, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;
    setState(() => playlist.name = name);
    _savePlaylists();
  }

  /// Append the working song to the show, with an Undo.
  void _commitShowSong() {
    final playlist = _showPlaylist;
    if (playlist == null) return;
    final label = _showDraft.pendingLabel, title = _showDraft.title;
    final song = _showDraft.commit();
    if (song == null) return;
    final item = SetlistItem(song.name, song.bpm);
    setState(() {
      playlist.items.add(item);
      _tapTempo.reset();
      _syncShowHint();
      _updateMetronomeTempo();
    });
    _savePlaylists();
    _showSnack('Added "${song.name}" at ${song.bpm} BPM', undo: () {
      setState(() {
        playlist.items.remove(item);
        _showDraft.setPendingLabel(label);
        _showDraft.title = title;
        _showDraft.setBpm(song.bpm.toDouble());
        _syncShowHint();
        _updateMetronomeTempo();
      });
      _savePlaylists();
    });
  }

  /// Edit the song's number and optional title; the song is named
  /// "1a. Title" (or just "1a" with no title).
  Future<void> _editShowLabel() async {
    final numberController = TextEditingController(text: _showDraft.pendingLabel);
    final titleController = TextEditingController(text: _showDraft.title);
    void done(BuildContext context) =>
        Navigator.pop(context, (numberController.text, titleController.text));
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Song'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: numberController,
              decoration: const InputDecoration(
                  labelText: 'Number', hintText: 'e.g. 7, 4c'),
              textInputAction: TextInputAction.next,
            ),
            TextField(
              controller: titleController,
              autofocus: true,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(
                  labelText: 'Title (optional)', hintText: 'e.g. Blue Moon'),
              onSubmitted: (_) => done(context),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel')),
          TextButton(onPressed: () => done(context), child: const Text('OK')),
        ],
      ),
    );
    if (result != null && mounted) {
      setState(() {
        _showDraft.setPendingLabel(result.$1.trim());
        _showDraft.title = result.$2;
      });
    }
  }

  /// Move to song [index] of the current playlist and start its count-in:
  /// the metronome starts on beat 1, the detector listens afresh, and the
  /// metronome pauses once the band locks onto the song's marking.
  void _goToSong(int index) {
    final playlist = _playlists[_currentPlaylistIndex];
    if (playlist.items.isEmpty) return;
    // Picking a song means playing to its target again.
    if (_mode == _ScreenMode.freeRunning) _setFreeRunning(false);
    _cancelLockStop();
    setState(() {
      _currentSetlistIndex = index.clamp(0, playlist.items.length - 1);
      _isMetronomePlaying = true;
      _metronomeController.reset();
      _updateMetronomeTempo();
      _tempoDetector.reset();
      _currentCalculatedBpm = 0;
      _displayGate.reset();
      _driftTracker.reset();
      _drift = null;
      _tempoLock.arm(playlist.items[_currentSetlistIndex].bpm.toDouble());
    });
  }

  bool get _isLastSong {
    final playlist = _playlists[_currentPlaylistIndex];
    return _currentSetlistIndex >= playlist.items.length - 1;
  }

  /// Next song; from the last song, go back to the top of the set (and say
  /// so) rather than wrapping silently.
  void _advanceSetlist() {
    if (_mode == _ScreenMode.show) return;
    final playlist = _playlists[_currentPlaylistIndex];
    if (playlist.items.isEmpty) return;
    if (_isLastSong) {
      _goToSong(0);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text('Back to the top of "${playlist.name}"'),
          duration: const Duration(seconds: 2),
        ));
    } else {
      _goToSong(_currentSetlistIndex + 1);
    }
  }

  void _previousSong() {
    if (_currentSetlistIndex > 0) _goToSong(_currentSetlistIndex - 1);
  }

  /// Bottom sheet listing the whole setlist; tap a song to jump to it.
  void _showSetlistSheet() {
    final playlist = _playlists[_currentPlaylistIndex];
    if (playlist.items.isEmpty) return;
    final total = playlistDuration(playlist);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) {
        final colors = Theme.of(context).colorScheme;
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.6,
          maxChildSize: 0.9,
          builder: (context, scroll) => Column(
            children: [
              ListTile(
                title: Text(playlist.name,
                    style: Theme.of(context).textTheme.titleLarge),
                subtitle: Text([
                  songCountLabel(playlist.items.length),
                  if (total.known > 0)
                    '${formatDuration(total.seconds)}'
                        '${total.known < playlist.items.length ? ' (${total.known} timed)' : ''}',
                ].join(' · ')),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.builder(
                  controller: scroll,
                  itemCount: playlist.items.length,
                  itemBuilder: (context, i) {
                    final song = playlist.items[i];
                    final isCurrent = i == _currentSetlistIndex;
                    return ListTile(
                      selected: isCurrent,
                      leading: CircleAvatar(
                        radius: 16,
                        backgroundColor: isCurrent
                            ? colors.primary
                            : colors.surfaceContainerHighest,
                        foregroundColor:
                            isCurrent ? colors.onPrimary : colors.onSurface,
                        child: Text('${i + 1}'),
                      ),
                      title: Text(song.name),
                      subtitle: Text([
                        '${song.bpm} BPM',
                        if (song.durationSeconds != null)
                          formatDuration(song.durationSeconds!),
                      ].join(' · ')),
                      trailing: isCurrent ? const Text('NOW') : null,
                      onTap: () {
                        Navigator.pop(context);
                        _goToSong(i);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _setupMidi() async {
    _midiSub = _midiCommand.onMidiPacketReceived?.listen((MidiPacket packet) {
      if (packet.data.isNotEmpty) {
        final status = packet.data[0];
        // 0x90 to 0x9F are Note On messages, 0xB0 to 0xBF are Control Change
        if ((status >= 0x90 && status <= 0x9F) ||
            (status >= 0xB0 && status <= 0xBF)) {
          // Simplistic trigger: any Note On or CC advances the setlist
          SchedulerBinding.instance.addPostFrameCallback((_) {
            _advanceSetlist();
          });
        }
      }
    });
  }

  Future<void> _requestMicPermissionAndStart() async {
    var status = await Permission.microphone.request();
    if (status.isGranted) {
      _startRecording();
    }
  }

  Future<void> _startRecording() async {
    if (await _audioRecorder.hasPermission()) {
      final stream = await _audioRecorder.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: _sampleRate,
        numChannels: 1,
      ));

      _tempoDetector.reset();
      setState(() => _isRecording = true);
      // Keep the screen on while listening (released when the mic is
      // turned off; the OS also drops it when the app leaves the screen).
      WakelockPlus.enable();

      _audioStreamSub = stream.listen((Uint8List data) {
        _processAudioBuffer(data);
      });
    }
  }

  void _stopRecording() {
    _audioStreamSub?.cancel();
    _audioStreamSub = null;
    _audioRecorder.stop();
    WakelockPlus.disable();
    setState(() {
      _isRecording = false;
      _currentCalculatedBpm = 0;
      _displayGate.reset();
      _drift = null;
    });
  }

  // True while listening is paused only because the app left the screen.
  bool _pausedInBackground = false;

  /// Stop listening when the app goes to the background or the screen locks
  /// (Android silences the mic there anyway, so detection would just burn
  /// battery on silence), and pick up again on return.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        if (_isRecording) {
          _pausedInBackground = true;
          _stopRecording();
        }
      case AppLifecycleState.resumed:
        if (_pausedInBackground) {
          _pausedInBackground = false;
          _startRecording();
        }
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  // Feed mic audio into the tempo detector; it emits a new estimate
  // roughly twice a second.
  void _processAudioBuffer(Uint8List data) {
    final before = _tempoDetector.current;
    _tempoDetector.addPcm16(data);
    final now = _tempoDetector.current;
    if (identical(before, now)) return;
    setState(() {
      _detectionConfidence = now?.confidence ?? 0;
      _currentCalculatedBpm = _displayGate.update(now, DateTime.now());
      final playlist = _playlists[_currentPlaylistIndex];
      _drift = playlist.items.isEmpty || _mode != _ScreenMode.setlist
          ? null
          : _driftTracker.update(_currentCalculatedBpm,
              playlist.items[_currentSetlistIndex].bpm.toDouble(),
              confidence: _displayGate.confidence);
    });

    if (_isMetronomePlaying &&
        _lockStopTimer == null &&
        _tempoLock.update(now, DateTime.now())) {
      // Locked on: let the metronome run a little longer, then stop it.
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Locked on ${now!.bpm.toStringAsFixed(1)} BPM — '
            'metronome stops in ${_runOnAfterLock.inSeconds} s'),
        duration: _runOnAfterLock,
      ));
      _lockStopTimer = Timer(_runOnAfterLock, () {
        _lockStopTimer = null;
        if (!mounted || !_isMetronomePlaying) return;
        setState(() {
          _isMetronomePlaying = false;
          _updateMetronomeTempo();
        });
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _chartTimer?.cancel();
    _lockStopTimer?.cancel();
    _audioStreamSub?.cancel();
    _audioRecorder.dispose();
    _midiSub?.cancel();
    _metronomeController.dispose();
    _bandLeader.removeListener(_onBandLeaderChanged);
    _bandLeader.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  // ==========================================================================
  // Band sync
  // ==========================================================================

  void _onBandLeaderChanged() {
    if (mounted) setState(() {});
  }

  /// What the leader broadcasts: polled a few times a second by
  /// [BandSyncLeader], which only re-advertises when something changed.
  BandSyncSnapshot _bandSyncSnapshot() {
    final playlist = _playlists[_currentPlaylistIndex];
    final details = BandSyncDetails(
        playlistName: playlist.name,
        songs: [for (final song in playlist.items) song.name],
        appVersion: _appVersion?.short);
    final hasSong = _mode == _ScreenMode.setlist && playlist.items.isNotEmpty;
    return (
      details: details,
      state: BandSyncState(
        sessionId: 0,
        metronomePlaying: _isMetronomePlaying,
        freeRunning: _mode != _ScreenMode.setlist,
        drift: _drift?.level,
        rushing: _drift?.isRushing ?? false,
        songIndex: hasSong ? _currentSetlistIndex : null,
        targetBpm: _currentTargetBpm,
        detectedBpm: _currentCalculatedBpm > 0 ? _currentCalculatedBpm : null,
        confidence: _isRecording ? _detectionConfidence : 0,
        detailsVersion: detailsVersionOf(details),
      ),
    );
  }

  Future<void> _toggleLeading() async {
    if (_bandLeader.isActive) {
      await _bandLeader.stop();
      _showSnack('Stopped leading the band');
      return;
    }
    if (_bandIcon == null) {
      _saveBandIcon(
          BandSyncIcon(math.Random().nextInt(bandSyncIconCount)));
    }
    final error = await _bandLeader.start(icon: _bandIcon);
    _showSnack(error ??
        'Leading the band as the ${_bandLeader.icon.name} — bandmates '
            'choose “Follow a leader”');
  }

  void _saveBandIcon(BandSyncIcon icon) {
    _bandIcon = icon;
    SharedPreferences.getInstance()
        .then((prefs) => prefs.setInt('bandIcon', icon.index));
  }

  Future<void> _chooseBandIcon() async {
    final current = _bandIcon ??
        (_bandLeader.isActive ? _bandLeader.icon : const BandSyncIcon(0));
    final icon = await showBandSyncIconPicker(context, current);
    if (icon == null || !mounted) return;
    setState(() => _saveBandIcon(icon));
    // A new icon needs a new session id: followers re-join.
    if (_bandLeader.isActive && _bandLeader.icon != icon) {
      await _bandLeader.stop();
      final error = await _bandLeader.start(icon: icon);
      _showSnack(error ??
          'Now leading as the ${icon.name} — bandmates need to re-join');
    }
  }

  /// Followers mirror the leader instead of listening themselves, so the
  /// mic, metronome and any broadcast stop while the follower screen is up.
  Future<void> _openFollower() async {
    if (_bandLeader.isActive) await _bandLeader.stop();
    final wasRecording = _isRecording;
    if (wasRecording) _stopRecording();
    if (_isMetronomePlaying) _toggleMetronome();
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => BandSyncFollowerScreen(appVersion: _appVersion)));
    if (wasRecording && mounted) _startRecording();
  }

  /// Choose a playlist; free-running mode ends if it was on.
  void _selectPlaylist(int index) {
    if (_mode == _ScreenMode.freeRunning) _setFreeRunning(false);
    setState(() {
      _currentPlaylistIndex = index;
      _currentSetlistIndex = 0;
      _updateMetronomeTempo();
    });
  }

  /// The app bar title: the playlist (or "Free running") with a drop-down.
  /// "Free run" is pinned at the top, above the playlists.
  Widget _buildPlaylistSwitcher(Playlist playlist) {
    const freeRun = -1;
    final free = _mode == _ScreenMode.freeRunning;
    return PopupMenuButton<int>(
      tooltip: 'Switch playlist',
      position: PopupMenuPosition.under,
      onSelected: (value) {
        if (value == freeRun) {
          _setFreeRunning(true);
        } else {
          _selectPlaylist(value);
        }
      },
      itemBuilder: (context) => [
        CheckedPopupMenuItem(
          value: freeRun,
          checked: free,
          child: const Text('Free run'),
        ),
        const PopupMenuDivider(),
        for (var i = 0; i < _playlists.length; i++)
          CheckedPopupMenuItem(
            value: i,
            checked: !free && i == _currentPlaylistIndex,
            child: Text(_playlists[i].name, overflow: TextOverflow.ellipsis),
          ),
      ],
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(free ? 'Free running' : playlist.name,
                overflow: TextOverflow.ellipsis),
          ),
          const Icon(Icons.arrow_drop_down),
        ],
      ),
    );
  }

  Widget _buildBandMenu() {
    final leading = _bandLeader.isActive;
    return PopupMenuButton<void Function()>(
      tooltip: 'Band sync',
      onSelected: (action) => action(),
      // Most bandmates follow, so that comes first.
      itemBuilder: (context) => [
        PopupMenuItem(
          value: _openFollower,
          child: const ListTile(
            leading: Icon(Icons.groups),
            title: Text('Follow a leader…'),
            contentPadding: EdgeInsets.zero,
          ),
        ),
        PopupMenuItem(
          value: _toggleLeading,
          child: ListTile(
            leading: const Icon(Icons.podcasts),
            title: Text(leading
                ? 'Leading as ${_bandLeader.icon.name} (${_bandLeader.code})'
                    '${_bandLeader.joinedCount > 0 ? ' · ${_bandLeader.joinedCount} joined' : ''}'
                : 'Lead the band'),
            trailing: leading ? const Icon(Icons.check) : null,
            contentPadding: EdgeInsets.zero,
          ),
        ),
        PopupMenuItem(
          value: _chooseBandIcon,
          child: ListTile(
            leading: _bandIcon == null
                ? const Icon(Icons.palette_outlined)
                : BandSyncIconBadge(_bandIcon!),
            title: const Text('Band icon…'),
            contentPadding: EdgeInsets.zero,
          ),
        ),
      ],
      // While leading, show the session icon so bandmates can check they
      // joined the right phone (the code is in the menu, for when two
      // nearby leaders happen to share an icon).
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        // A fixed slot, so the title doesn't shift when leading starts; a red
        // dot marks an error.
        child: SizedBox(
          width: 32,
          height: 32,
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (!leading)
                const Icon(Icons.podcasts)
              else
                BandSyncIconBadge(_bandLeader.icon, size: 28),
              if (leading && _bandLeader.error != null)
                const Positioned(
                  top: 0,
                  right: 0,
                  child: Icon(Icons.circle, size: 10, color: Colors.redAccent),
                ),
            ],
          ),
        ),
      ),
    );
  }

  // ==========================================================================
  // Playlist management
  // ==========================================================================

  void _openPlaylistEditor(Playlist playlist) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlaylistEditScreen(
          playlist: playlist,
          onChanged: () {
            setState(_updateMetronomeTempo);
            _savePlaylists();
          },
        ),
      ),
    );
  }

  /// Run [change] on the playlist list while keeping the current playlist
  /// (and song) selected, wherever it ends up.
  void _changePlaylists(void Function() change) {
    final current = _playlists[_currentPlaylistIndex];
    setState(() {
      change();
      final i = _playlists.indexOf(current);
      if (i >= 0) {
        _currentPlaylistIndex = i;
      } else {
        // The current playlist went away: fall back to a neighbour.
        _currentPlaylistIndex =
            _currentPlaylistIndex.clamp(0, _playlists.length - 1);
        _currentSetlistIndex = 0;
      }
      _updateMetronomeTempo();
    });
    _savePlaylists();
  }

  void _reorderPlaylists(int oldIndex, int newIndex) {
    _changePlaylists(() {
      _playlists.insert(newIndex, _playlists.removeAt(oldIndex));
    });
  }

  void _duplicatePlaylist(int index) {
    final original = _playlists[index];
    _changePlaylists(() {
      // The copy appears right below the original in the open drawer.
      _playlists.insert(index + 1, original.copy(name: '${original.name} (copy)'));
    });
  }

  Future<void> _confirmDeletePlaylist(int index) async {
    final playlist = _playlists[index];
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete "${playlist.name}"?'),
        content: Text('Its ${songCountLabel(playlist.items.length)} will be removed.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    // Close the drawer so the Undo snackbar isn't hidden behind it.
    Navigator.pop(context);

    final wasCurrent = index == _currentPlaylistIndex;
    final songIndex = _currentSetlistIndex;
    _changePlaylists(() => _playlists.removeAt(index));
    _showSnack('Deleted "${playlist.name}"', undo: () {
      _changePlaylists(() => _playlists.insert(index, playlist));
      if (wasCurrent) {
        setState(() {
          _currentPlaylistIndex = index;
          _currentSetlistIndex = songIndex;
          _updateMetronomeTempo();
        });
      }
    });
  }

  Future<void> _sharePlaylist(Playlist playlist) async {
    await SharePlus.instance.share(ShareParams(
      text: playlistToText(playlist),
      subject: '${playlist.name} (Beth setlist)',
    ));
  }

  /// [base], or "[base] (2)", "(3)"… if a playlist already has that name.
  String _uniquePlaylistName(String base) {
    final names = _playlists.map((p) => p.name).toSet();
    if (!names.contains(base)) return base;
    for (var n = 2;; n++) {
      final candidate = '$base ($n)';
      if (!names.contains(candidate)) return candidate;
    }
  }

  Future<void> _showImportDialog() async {
    final controller = TextEditingController();
    var preview = parsePlaylistText('');
    final result = await showDialog<PlaylistImport>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          void update() =>
              setDialogState(() => preview = parsePlaylistText(controller.text));
          final songs = preview.songCount;
          final skipped = preview.skippedLines.length;
          return AlertDialog(
            title: const Text('Import Playlist'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Paste a setlist shared from Beth, or one song per '
                    'line like "Superstition, 100".',
                    style: TextStyle(color: Colors.grey[400], fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: controller,
                    minLines: 4,
                    maxLines: 10,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      hintText: '# Setlist: Friday Gig\nSuperstition, 100\nValerie, 118',
                    ),
                    onChanged: (_) => update(),
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      icon: const Icon(Icons.content_paste),
                      label: const Text('Paste'),
                      onPressed: () async {
                        final data = await Clipboard.getData(Clipboard.kTextPlain);
                        if (data?.text == null) return;
                        controller.text = data!.text!;
                        update();
                      },
                    ),
                  ),
                  Text(
                    songs == 0
                        ? (controller.text.trim().isEmpty ? '' : 'No songs found')
                        : 'Found ${songCountLabel(songs)}'
                            '${preview.playlists.length > 1 ? ' in ${preview.playlists.length} playlists' : ''}'
                            '${skipped > 0 ? ' · $skipped line${skipped == 1 ? '' : 's'} skipped' : ''}',
                    style: TextStyle(
                        color: songs == 0 ? Colors.redAccent : Colors.grey[300]),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: songs == 0 ? null : () => Navigator.pop(context, preview),
                child: const Text('Import'),
              ),
            ],
          );
        },
      ),
    );
    if (result == null || result.playlists.isEmpty || !mounted) return;
    _addImportedPlaylists(result);
  }

  /// Append [result]'s playlists (renamed if a name is taken) and switch to
  /// the first of them.
  void _addImportedPlaylists(PlaylistImport result) {
    final first = _playlists.length;
    setState(() {
      for (final p in result.playlists) {
        p.name = _uniquePlaylistName(p.name);
        _playlists.add(p);
      }
      // Switch to the (first) imported playlist.
      _currentPlaylistIndex = first;
      _currentSetlistIndex = 0;
      _updateMetronomeTempo();
    });
    _savePlaylists();
    final skipped = result.skippedLines.length;
    _showSnack('Imported "${_playlists[first].name}" '
        '(${songCountLabel(result.songCount)}'
        '${skipped > 0 ? ', $skipped line${skipped == 1 ? '' : 's'} skipped' : ''})');
  }

  // ==========================================================================
  // Backup and restore (all playlists, to a file wherever the system's
  // pickers can reach: Files / iCloud Drive on iOS, Drive or the phone's
  // storage on Android)
  // ==========================================================================

  static const MethodChannel _filesChannel = MethodChannel('beth/files');

  /// Saves a backup file. Android: the system "Save to…" picker (Downloads,
  /// Drive, …; see MainActivity). Elsewhere: the share sheet, whose "Save to
  /// Files" reaches iCloud Drive and the phone on iOS.
  Future<void> _backUpPlaylists() async {
    final now = DateTime.now();
    final name = backupFileName(now);
    final bytes =
        utf8.encode(playlistsToBackup(_playlists,
            savedAt: now, appVersion: _appVersion?.label));
    final n = _playlists.length;
    final saved = 'Backed up $n playlist${n == 1 ? '' : 's'}';
    if (defaultTargetPlatform == TargetPlatform.android) {
      try {
        final ok = await _filesChannel.invokeMethod<bool>('saveFile', {
          'name': name,
          'mimeType': 'application/json',
          'bytes': bytes,
        });
        if (ok == true && mounted) _showSnack('$saved to $name');
      } on PlatformException catch (e) {
        if (mounted) _showSnack('Couldn’t save the backup (${e.message})');
      }
      return;
    }
    final result = await SharePlus.instance.share(ShareParams(
      files: [XFile.fromData(bytes, mimeType: 'application/json')],
      fileNameOverrides: [name],
      subject: name,
    ));
    if (!mounted) return;
    // Only confirm when the platform says a target was picked.
    if (result.status == ShareResultStatus.success) _showSnack(saved);
  }

  Future<void> _restoreFromFile() async {
    const types = XTypeGroup(
      label: 'Beth backups and setlists',
      extensions: ['json', 'txt'],
      mimeTypes: ['application/json', 'text/plain', 'application/octet-stream'],
      uniformTypeIdentifiers: ['public.json', 'public.plain-text'],
    );
    final XFile? file;
    try {
      file = await openFile(acceptedTypeGroups: const [types]);
    } catch (e) {
      _showSnack('Couldn’t open the file picker');
      return;
    }
    if (file == null || !mounted) return;
    final String text;
    try {
      text = await file.readAsString();
    } catch (_) {
      if (mounted) _showSnack('Couldn’t read ${file.name}');
      return;
    }
    if (!mounted) return;
    final result = parsePlaylistText(text,
        fallbackName: file.name.replaceFirst(RegExp(r'\.[^.]*$'), ''));
    if (result.playlists.isEmpty) {
      _showSnack('No playlists found in ${file.name}');
      return;
    }

    final n = result.playlists.length;
    final songs = result.songCount;
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(result.isBackup ? 'Restore backup?' : 'Import playlists?'),
        content: Text(
          '${file!.name}\n'
          '$n playlist${n == 1 ? '' : 's'}, ${songCountLabel(songs)}\n\n'
          'Add ${n == 1 ? 'it' : 'them'} to your playlists, or replace all '
          'of your playlists?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'replace'),
            child: const Text('Replace all'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'add'),
            child: const Text('Add'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    switch (choice) {
      case 'add':
        _addImportedPlaylists(result);
      case 'replace':
        _replacePlaylists(result.playlists);
    }
  }

  /// Swap in [playlists] for all of the current ones, with Undo.
  void _replacePlaylists(List<Playlist> playlists) {
    final old = _playlists;
    final oldPlaylist = _currentPlaylistIndex;
    final oldSong = _currentSetlistIndex;
    void show(List<Playlist> list, int playlist, int song) {
      setState(() {
        _playlists = list;
        _currentPlaylistIndex = playlist;
        _currentSetlistIndex = song;
        _updateMetronomeTempo();
      });
      _savePlaylists();
    }

    show(playlists, 0, 0);
    final n = playlists.length;
    _showSnack('Restored $n playlist${n == 1 ? '' : 's'}',
        undo: () => show(old, oldPlaylist, oldSong));
  }

  void _showSnack(String message, {VoidCallback? undo}) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        persist: false,
        duration: const Duration(seconds: 4),
        action: undo == null ? null : SnackBarAction(label: 'Undo', onPressed: undo),
      ));
  }

  Widget _buildDrawer() {
    return Drawer(
      // Wider in landscape, where the safe area (camera cut-out) takes some
      // of the default 304 px and the header would otherwise wrap.
      width: MediaQuery.orientationOf(context) == Orientation.landscape
          ? 400
          : null,
      // Keep the bottom items (e.g. Import Playlist) clear of the system
      // navigation bar; the header still fills in under the status bar.
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            // Slim header: title plus the playlist-level actions, in place of
            // a tall banner and three list rows.
            Container(
              color: Colors.teal,
              padding: EdgeInsets.fromLTRB(
                  16, MediaQuery.paddingOf(context).top + 4, 4, 4),
              child: Row(
                children: [
                  const Expanded(
                    child: Text('Playlists',
                        style: TextStyle(color: Colors.white, fontSize: 22)),
                  ),
                  // While building a show this is the Done button; otherwise
                  // one + menu with the three ways to add a playlist.
                  if (_mode == _ScreenMode.show)
                    IconButton(
                      tooltip: 'Done building show',
                      color: Colors.white,
                      icon: const Icon(Icons.check),
                      onPressed: () {
                        Navigator.pop(context); // close drawer
                        _setShowMode(false);
                      },
                    )
                  else
                    PopupMenuButton<String>(
                      tooltip: 'Add a playlist',
                      icon: const Icon(Icons.add, color: Colors.white),
                      onSelected: (action) {
                        Navigator.pop(context); // close drawer
                        switch (action) {
                          case 'new':
                            _showAddPlaylistDialog();
                          case 'import':
                            _showImportDialog();
                          case 'show':
                            _setShowMode(true);
                        }
                      },
                      itemBuilder: (context) => const [
                        PopupMenuItem(
                          value: 'new',
                          child: ListTile(
                            leading: Icon(Icons.playlist_add),
                            title: Text('New playlist'),
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                        PopupMenuItem(
                          value: 'show',
                          child: ListTile(
                            leading: Icon(Icons.auto_fix_high),
                            title: Text('Build a show'),
                            subtitle: Text('Tap or play tempos to build one'),
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                        PopupMenuItem(
                          value: 'import',
                          child: ListTile(
                            leading: Icon(Icons.download),
                            title: Text('Import…'),
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
            Expanded(
              // Long-press and drag to reorder.
              child: ReorderableListView.builder(
                itemCount: _playlists.length,
                onReorderItem: _reorderPlaylists,
                itemBuilder: (context, index) {
                  final playlist = _playlists[index];
                  final total = playlistDuration(playlist);
                  return ListTile(
                    key: ObjectKey(playlist),
                    title: Text(playlist.name),
                    subtitle: Text([
                      songCountLabel(playlist.items.length),
                      if (total.known > 0) formatDuration(total.seconds),
                    ].join(' · ')),
                    selected: _currentPlaylistIndex == index,
                    onTap: () {
                      _selectPlaylist(index);
                      Navigator.pop(context);
                    },
                    trailing: PopupMenuButton<String>(
                      tooltip: 'Playlist actions',
                      onSelected: (action) {
                        switch (action) {
                          case 'edit':
                            _openPlaylistEditor(playlist);
                          case 'duplicate':
                            _duplicatePlaylist(index);
                          case 'share':
                            _sharePlaylist(playlist);
                          case 'delete':
                            _confirmDeletePlaylist(index);
                        }
                      },
                      itemBuilder: (context) => [
                        const PopupMenuItem(
                          value: 'edit',
                          child: ListTile(leading: Icon(Icons.edit), title: Text('Edit')),
                        ),
                        const PopupMenuItem(
                          value: 'duplicate',
                          child: ListTile(leading: Icon(Icons.copy), title: Text('Duplicate')),
                        ),
                        const PopupMenuItem(
                          value: 'share',
                          child: ListTile(leading: Icon(Icons.share), title: Text('Share')),
                        ),
                        // Keep at least one playlist.
                        if (_playlists.length > 1)
                          const PopupMenuItem(
                            value: 'delete',
                            child: ListTile(
                              leading: Icon(Icons.delete, color: Colors.redAccent),
                              title: Text('Delete'),
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.settings),
              title: const Text('Settings'),
              onTap: () {
                Navigator.pop(context); // close drawer
                _showSettings();
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showAddPlaylistDialog() {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('New Playlist'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Playlist Name'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () {
                final newName = controller.text.trim();
                if (newName.isNotEmpty) {
                  setState(() {
                    _playlists.add(Playlist(newName, []));
                  });
                  _savePlaylists();
                }
                Navigator.pop(context);
              },
              child: const Text('Create'),
            ),
          ],
        );
      },
    );
  }

  // ==========================================================================
  // Tempo graph
  // ==========================================================================

  static const double _minChartWindowSeconds = 30;

  /// Seconds of history the time axis shows: just the span that actually
  /// has readings (at least 30 s, at most the full history window).
  double _chartWindowSeconds() {
    final now = _timeCounterMs / 1000.0;
    for (final spot in _bpmHistory) {
      if (!spot.x.isNaN) {
        return (now - spot.x)
            .clamp(_minChartWindowSeconds, _historyWindowSeconds)
            .toDouble();
      }
    }
    return _minChartWindowSeconds;
  }

  /// The range the detector currently favours (shaded on the graph).
  RangeValues get _bandRange => switch (_mode) {
        _ScreenMode.freeRunning => _commonTempoRange,
        _ScreenMode.show => _showTempoRange,
        _ScreenMode.setlist => _preferredRange,
      };

  /// The current song's BPM, or null with an empty playlist.
  double? get _currentTargetBpm {
    final playlist = _playlists[_currentPlaylistIndex];
    if (playlist.items.isEmpty || _mode != _ScreenMode.setlist) return null;
    return playlist.items[_currentSetlistIndex].bpm.toDouble();
  }

  /// BPM axis range fitted to the readings currently on screen. Returns
  /// (minY, maxY, step).
  (double, double, double) _chartYRange(double minX) {
    double? lo, hi;
    for (final spot in _bpmHistory) {
      if (spot.x.isNaN || spot.x < minX) continue;
      lo = lo == null ? spot.y : math.min(lo, spot.y);
      hi = hi == null ? spot.y : math.max(hi, spot.y);
    }
    // No readings yet: frame the preferred range.
    lo ??= _preferredRange.start;
    hi ??= _preferredRange.end;
    // Keep the target line in view so drift can be seen against it.
    final target = _currentTargetBpm;
    if (target != null) {
      lo = math.min(lo, target);
      hi = math.max(hi, target);
    }

    // At least 30 BPM of span so a steady tempo isn't magnified into noise.
    if (hi - lo < 30) {
      final mid = (lo + hi) / 2;
      lo = mid - 15;
      hi = mid + 15;
    }
    final span = hi - lo;
    final step = span <= 40 ? 10.0 : (span <= 90 ? 20.0 : 40.0);
    // Half a step of padding at each end; the readout has its own strip
    // above the plot, so no headroom is needed.
    var minY = ((lo - step / 2) / step).floorToDouble() * step;
    var maxY = ((hi + step / 2) / step).ceilToDouble() * step;
    minY = math.max(0, minY);
    maxY = math.min(300, maxY);
    return (minY, maxY, step);
  }

  static String _formatAgo(double seconds) {
    final s = seconds.round();
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  Widget _buildTempoChart(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final now = _timeCounterMs / 1000.0;
    final window = _chartWindowSeconds();
    final labelInterval = window <= 60 ? 10.0 : (window <= 150 ? 30.0 : 60.0);
    final (minY, maxY, yStep) = _chartYRange(now - window);
    // Plot against "seconds ago" (now = 0, past is negative) so ticks land
    // on round ages: 4:00, 3:00, 2:00, 1:00, now.
    final spots = [
      for (final spot in _bpmHistory)
        spot.x.isNaN ? spot : FlSpot(spot.x - now, spot.y),
    ];
    return LineChart(
      // No tween between updates: the graph changes ~3 times a second, and
      // the default 150 ms animation made the whole screen redraw ~30 times
      // a second (most of the app's battery use while listening).
      duration: Duration.zero,
      LineChartData(
        gridData: FlGridData(
          show: true,
          drawVerticalLine: false,
          horizontalInterval: yStep,
        ),
        titlesData: FlTitlesData(
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 24,
              interval: labelInterval,
              getTitlesWidget: (value, meta) {
                // fl_chart also labels the window edges; skip them unless
                // they fall on a round age.
                if (value.round() % labelInterval.round() != 0) {
                  return const SizedBox.shrink();
                }
                return SideTitleWidget(
                  meta: meta,
                  fitInside: SideTitleFitInsideData.fromTitleMeta(meta),
                  child: Text(
                    value == 0 ? 'now' : _formatAgo(-value),
                    style: TextStyle(color: Colors.grey[500], fontSize: 10),
                  ),
                );
              },
            ),
          ),
          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 40,
              interval: yStep,
              getTitlesWidget: (value, meta) {
                // Skip off-step edge labels that would collide with a
                // neighbouring label.
                if (value % yStep != 0) return const SizedBox.shrink();
                return SideTitleWidget(
                  meta: meta,
                  child: Text(
                    value.round().toString(),
                    style: TextStyle(color: Colors.grey[400], fontSize: 12),
                  ),
                );
              },
            ),
          ),
          topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
        ),
        borderData: FlBorderData(show: true),
        minY: minY,
        maxY: maxY,
        // The song's target BPM, to see drift against.
        extraLinesData: ExtraLinesData(horizontalLines: [
          if (_currentTargetBpm != null)
            HorizontalLine(
              y: _currentTargetBpm!,
              color: Colors.white.withAlpha(170),
              strokeWidth: 1.5,
              dashArray: const [6, 4],
            ),
        ]),
        rangeAnnotations: RangeAnnotations(
          horizontalRangeAnnotations: [
            // fl_chart doesn't clip range annotations to the plot, so clamp
            // the band to the visible BPM range or it spills over the slider
            // and the controls when the preferred range is wider.
            HorizontalRangeAnnotation(
              y1: _bandRange.start.clamp(minY, maxY),
              y2: _bandRange.end.clamp(minY, maxY),
              color: colors.primary.withAlpha(25),
            ),
          ],
        ),
        minX: -window,
        maxX: 0,
        clipData: const FlClipData.all(),
        lineBarsData: [
          LineChartBarData(
            spots: spots,
            isCurved: true,
            preventCurveOverShooting: true,
            color: colors.primary,
            barWidth: 3,
            isStrokeCapRound: true,
            dotData: const FlDotData(show: false),
            belowBarData: BarAreaData(
              show: true,
              color: colors.primary.withAlpha(51),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTempoReadout(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hasTempo = _currentCalculatedBpm > 0;
    // In show and free-running modes the half/double-time scale applies to
    // what's shown.
    final scale = switch (_mode) {
      _ScreenMode.show => _showDraft.scale,
      _ScreenMode.freeRunning => _freeScale,
      _ScreenMode.setlist => ShowScale.normal,
    };
    final shownBpm = _mode == _ScreenMode.show
        ? _showDraft.shown(_currentCalculatedBpm)
        : _mode == _ScreenMode.freeRunning && _freeTapBpm != null
            ? ShowDraft.foldToAnchor(
                _currentCalculatedBpm * scale.factor, _freeTapBpm!)
            : _currentCalculatedBpm * scale.factor;
    final parts = shownBpm.toStringAsFixed(1).split('.');
    final drift = hasTempo ? _drift : null;
    // A fixed height, so the plot doesn't resize when the badge comes and goes.
    return SizedBox(
      height: _readoutHeight,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // The mic toggle is pinned to the left of the readout. The readout
          // keeps clear of it (48 px each side, so it stays centred).
          Align(
            alignment: Alignment.centerLeft,
            child: IconButton(
              tooltip: _isRecording ? 'Stop listening' : 'Start listening',
              icon: Icon(_isRecording ? Icons.mic : Icons.mic_off),
              color: _isRecording ? Colors.redAccent : Colors.grey,
              onPressed: () {
                if (_isRecording) {
                  _stopRecording();
                } else {
                  _startRecording();
                }
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 48),
            child: FittedBox(
          fit: BoxFit.scaleDown,
          child: hasTempo
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Text.rich(
                      TextSpan(children: [
                        TextSpan(
                          text: parts[0],
                          style: const TextStyle(
                              fontSize: 52, fontWeight: FontWeight.w800, height: 1.1),
                        ),
                        TextSpan(
                          text: '.${parts[1]}',
                          style: const TextStyle(
                              fontSize: 26, fontWeight: FontWeight.w600),
                        ),
                        if (scale != ShowScale.normal)
                          TextSpan(
                            text: scale == ShowScale.half ? ' ×½' : ' ×2',
                            style: TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.w700,
                                color: colors.secondary),
                          ),
                        TextSpan(
                          text: '  BPM',
                          style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: Colors.grey[400]),
                        ),
                      ]),
                      // The number takes the drift colour: green / amber / red.
                      style: TextStyle(color: _driftColor(drift) ?? colors.onSurface),
                    ),
                    if (drift != null) ...[
                      const SizedBox(width: 16),
                      _buildDriftBadge(drift),
                    ],
                  ],
                )
              : GestureDetector(
                  // "Mic off" is a big target: tap it to start listening.
                  behavior: HitTestBehavior.opaque,
                  onTap: _isRecording ? null : _startRecording,
                  child: Text(
                    _isRecording ? 'Listening…' : 'Mic off',
                    style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.w600,
                        color: Colors.grey[400]),
                  ),
                ),
            ),
          ),
        ],
      ),
    );
  }

  static const double _readoutHeight = 64;

  static Color? _driftColor(TempoDrift? drift) => switch (drift?.level) {
        DriftLevel.onTempo => Colors.greenAccent,
        DriftLevel.drifting => Colors.amber,
        DriftLevel.off => Colors.redAccent,
        null => null,
      };

  /// A filled arrow with the amount, and "rushing" / "dragging" under it
  /// (a check and "on tempo" when on tempo), in the drift colour. The arrow
  /// is large, like the CYD's.
  Widget _buildDriftBadge(TempoDrift drift) {
    final color = _driftColor(drift)!;
    final onTempo = drift.level == DriftLevel.onTempo;
    final amount = drift.deltaBpm.abs().toStringAsFixed(1);
    final octave = drift.octave == 2
        ? ' · at 2× time'
        : drift.octave == 0.5
            ? ' · at ½ time'
            : '';
    final label = onTempo
        ? 'on tempo'
        : drift.isRushing
            ? 'rushing'
            : 'dragging';
    // The arrow on the left, the amount and the word stacked to its right
    // with a shared left edge, as on the CYD.
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          onTempo
              ? Icons.check_circle
              : drift.isRushing
                  ? Icons.arrow_drop_up
                  : Icons.arrow_drop_down,
          size: onTempo ? 28 : 44,
          color: color,
        ),
        SizedBox(width: onTempo ? 6 : 0),
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!onTempo)
              Text(
                '${drift.isRushing ? '+' : '−'}$amount',
                style: TextStyle(
                    color: color,
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                    height: 1.1),
              ),
            Text(
              '$label$octave',
              style: TextStyle(
                  color: color,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  height: 1.1),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildConfidenceIndicator(BuildContext context) {
    // Thresholds match what the detector reports in practice: a solid
    // drum groove is ~0.9, sparse piano ~0.3, noise < 0.1.
    final hasEstimate = _isRecording && _tempoDetector.current != null;
    final c = _detectionConfidence;
    final (Color color, String label) = !hasEstimate
        ? (Colors.grey, 'No beat')
        : c >= 0.4
            ? (Colors.greenAccent, 'Strong')
            : c >= 0.2
                ? (Colors.amber, 'Fair')
                : (Colors.redAccent, 'Weak');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface.withAlpha(170),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              boxShadow: [
                if (hasEstimate) BoxShadow(color: color.withAlpha(160), blurRadius: 6),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Text(
            hasEstimate ? '$label  ${(c * 100).round()}%' : label,
            style: TextStyle(color: Colors.grey[300], fontSize: 11),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoadingPlaylists) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    final playlist = _playlists[_currentPlaylistIndex];
    
    // Fallback if the active playlist has no songs
    final currentItem = playlist.items.isNotEmpty
        ? playlist.items[_currentSetlistIndex]
        : SetlistItem('Empty Playlist', 120);

    return PopScope(
      canPop: defaultTargetPlatform != TargetPlatform.android,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _confirmExit();
      },
      child: Scaffold(
      appBar: AppBar(
        // The Beth mark opens the playlists drawer. A vertical "more" mark
        // is part of the button so it reads as a menu, in the same space.
        leading: Builder(
          builder: (context) => IconButton(
            tooltip: 'Playlists',
            onPressed: () => Scaffold.of(context).openDrawer(),
            // The image has padding around the mark; 40 makes the mark itself
            // about the size of a regular toolbar icon.
            icon: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.center,
              children: [
                Image.asset('assets/branding/splash.png', height: 40),
                const Positioned(
                  left: -6,
                  child: Icon(Icons.more_vert, size: 18),
                ),
              ],
            ),
          ),
        ),
        title: _mode == _ScreenMode.show
            ? InkWell(
                onTap: _renameShowPlaylist,
                borderRadius: BorderRadius.circular(8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(playlist.name, overflow: TextOverflow.ellipsis),
                    ),
                    const SizedBox(width: 8),
                    const Icon(Icons.edit, size: 18),
                  ],
                ),
              )
            : _buildPlaylistSwitcher(playlist),
        actions: [
          _buildBandMenu(),
        ],
      ),
      drawer: _buildDrawer(),
      // Keep content clear of the system bars (edge-to-edge; in landscape
      // this also keeps clear of the camera cut-out).
      body: SafeArea(
        top: false,
        child: _mode == _ScreenMode.freeRunning
            // Free-running: just the graph, full screen, either orientation.
            ? _buildGraphSection(context)
            : MediaQuery.orientationOf(context) == Orientation.landscape
                // Landscape: graph on the left, metronome and setlist on the right.
                ? Row(
                    children: [
                      Expanded(child: _buildGraphSection(context)),
                      const VerticalDivider(width: 1, thickness: 2),
                      Expanded(
                        child: _buildControlsSection(context, playlist, currentItem,
                            landscape: true),
                      ),
                    ],
                  )
                // Portrait: graph above, metronome and setlist below.
                : Column(
                    children: [
                      Expanded(flex: 2, child: _buildGraphSection(context)),
                      const Divider(height: 1, thickness: 2),
                      Expanded(
                        flex: 3,
                        child: _buildControlsSection(context, playlist, currentItem),
                      ),
                    ],
                  ),
      ),
    ));
  }

  /// Top (portrait) / left (landscape): preferred-range slider and the tempo
  /// graph with its overlays.
  Widget _buildGraphSection(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // The detected tempo has its own strip above the plot, so it never
          // covers the graph.
          _buildTempoReadout(context),
          // Free-running scale and tap (setlist mode has no extra controls;
          // its listening window is in the drawer).
          if (_mode == _ScreenMode.freeRunning)
            Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 4,
              children: [
                _buildScaleSelector(_freeScale, (picked) {
                  // Like show mode, choosing a scale drops the tap anchor.
                  _freeScale = ShowScale.select(_freeScale, picked);
                  _freeTapBpm = null;
                  _tempoDetector.expectedBpm = _commonTempoBpm;
                }),
                OutlinedButton.icon(
                  onPressed: _freeTap,
                  icon: const Icon(Icons.touch_app),
                  label: Text(_freeTapBpm == null
                      ? 'Tap'
                      : 'Tap ${_freeTapBpm!.round()}'),
                ),
              ],
            ),
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(child: _buildTempoChart(context)),
                // Confidence light along the bottom of the plot.
                if (_showConfidenceMeter)
                  Positioned(
                    bottom: 30, // just above the time labels
                    left: 40,
                    right: 0,
                    child: IgnorePointer(
                      child: Center(child: _buildConfidenceIndicator(context)),
                    ),
                  ),
                // History length, bottom-right of the plot.
                Positioned(
                  bottom: 30,
                  right: 4,
                  child: _buildHistoryChip(context),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// The pulsing metronome circle; also the play/stop button.
  Widget _buildMetronomeCircle(
      BuildContext context, Playlist playlist, SetlistItem currentItem,
      {double size = 136}) {
    final show = _mode == _ScreenMode.show;
    final enabled = show ? _showDraft.bpm != null : playlist.items.isNotEmpty;
    return Semantics(
      button: true,
      label: _isMetronomePlaying ? 'Stop metronome' : 'Start metronome',
      child: GestureDetector(
        onTap: !enabled ? null : _toggleMetronome,
        child: AnimatedBuilder(
          animation: _pulseAnimation,
          builder: (context, child) {
            return Container(
              width: size,
              height: size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _isMetronomePlaying && enabled
                    ? Theme.of(context).colorScheme.secondary
                        .withAlpha(((1.0 - _pulseAnimation.value) * 255).toInt())
                    : Theme.of(context).colorScheme.surfaceContainerHighest,
                boxShadow: [
                  if (_isMetronomePlaying && enabled)
                    BoxShadow(
                      color: Theme.of(context)
                          .colorScheme
                          .secondary
                          .withAlpha(((0.5 * (1.0 - _pulseAnimation.value)) * 255).toInt()),
                      blurRadius: 30,
                      spreadRadius: 10,
                    ),
                ],
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  // Spacer matching the icon below keeps the
                  // number centred in the circle.
                  SizedBox(height: size * 0.2),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      show ? '${_showDraft.bpm ?? '—'}' : '${currentItem.bpm}',
                      style: TextStyle(
                        fontSize: size * 0.35,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  Icon(
                    _isMetronomePlaying ? Icons.stop_rounded : Icons.play_arrow_rounded,
                    size: size * 0.2,
                    color: _isMetronomePlaying ? Colors.redAccent : Colors.greenAccent,
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  /// Saves the heard tempo as the current song's BPM.
  Widget _buildCaptureButton(Playlist playlist) {
    return FilledButton.tonalIcon(
      onPressed: playlist.items.isEmpty || _currentCalculatedBpm <= 0
          ? null
          : _captureDetectedBpm,
      icon: const Icon(Icons.hearing),
      label: Text(_currentCalculatedBpm > 0
          ? 'Capture ${_currentCalculatedBpm.round()}'
          : 'Capture'),
    );
  }

  /// "SONG n OF m", name, time signature, notes and up next; tap for the
  /// setlist sheet.
  Widget _buildSongInfo(
      BuildContext context, Playlist playlist, SetlistItem currentItem) {
    return InkWell(
      onTap: playlist.items.isEmpty ? null : _showSetlistSheet,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  playlist.items.isEmpty
                      ? 'CURRENT'
                      : 'SONG ${_currentSetlistIndex + 1} OF ${playlist.items.length}',
                  style: TextStyle(
                    color: Colors.grey[400],
                    letterSpacing: 2,
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                if (playlist.items.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Icon(Icons.queue_music, size: 16, color: Colors.grey[400]),
                ],
              ],
            ),
            const SizedBox(height: 8),
            Text(
              currentItem.name,
              style: Theme.of(context).textTheme.headlineSmall,
              textAlign: TextAlign.center,
            ),
            if (playlist.items.isNotEmpty) ...[
              if (currentItem.durationSeconds != null) ...[
                const SizedBox(height: 4),
                Text(
                  formatDuration(currentItem.durationSeconds!),
                  style: TextStyle(color: Colors.grey[400], fontSize: 13),
                ),
              ],
              const SizedBox(height: 10),
              Text(
                _isLastSong
                    ? 'Last song of the set'
                    : 'Up next: ${playlist.items[_currentSetlistIndex + 1].name}'
                        ' · ${playlist.items[_currentSetlistIndex + 1].bpm}',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.grey[500], fontSize: 13),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// −5 −1 +1 +5 in one compact row (landscape). Scales down to fit narrow
  /// panels, e.g. beside the camera cut-out on an iPhone.
  Widget _buildNudgeRow(Playlist playlist) {
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: _nudgeRowButtons(playlist),
    );
  }

  Widget _nudgeRowButtons(Playlist playlist) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final d in const [-5, -1, 1, 5])
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3),
            child: SizedBox(
              width: 48,
              height: 36,
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                onPressed:
                    !_canNudge(playlist) ? null : () => _nudgeCurrentSongBpm(d),
                child: Text(
                  d > 0 ? '+$d' : '−${-d}',
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// The ½x / 1x / 2x selector shared by show and free-running modes.
  /// [onPicked] runs inside setState.
  Widget _buildScaleSelector(
      ShowScale scale, void Function(ShowScale picked) onPicked) {
    return SegmentedButton<ShowScale>(
      showSelectedIcon: false,
      emptySelectionAllowed: true,
      style: const ButtonStyle(visualDensity: VisualDensity.compact),
      segments: const [
        ButtonSegment(value: ShowScale.half, label: Text('½x')),
        ButtonSegment(value: ShowScale.normal, label: Text('1x')),
        ButtonSegment(value: ShowScale.twice, label: Text('2x')),
      ],
      selected: {scale},
      // Tapping the active option arrives as an empty selection.
      onSelectionChanged: (s) =>
          setState(() => onPicked(s.isEmpty ? scale : s.first)),
    );
  }

  /// Show creation mode's bottom (portrait) / right (landscape) panel:
  /// working BPM on the metronome circle with nudges, the half/double-time
  /// scale, Capture and Tap, and the song number with Commit.
  Widget _buildShowControls(
      BuildContext context, Playlist playlist, SetlistItem currentItem,
      {bool landscape = false}) {
    final draft = _showDraft;
    final heard = _currentCalculatedBpm > 0;
    final label = draft.pendingLabel.trim();
    final duplicate = ShowDraft.isDuplicate(label, [for (final s in playlist.items) s.name]);

    final scaleSelector = _buildScaleSelector(draft.scale, (picked) {
      draft.selectScale(picked);
      _syncShowHint();
    });

    final captureTap = Wrap(
      alignment: WrapAlignment.center,
      spacing: 12,
      runSpacing: 8,
      children: [
        FilledButton.tonalIcon(
          onPressed: heard ? _showCapture : null,
          icon: const Icon(Icons.hearing),
          label: Text(heard
              ? 'Capture ${draft.scaled(_currentCalculatedBpm)}'
              : 'Capture'),
        ),
        OutlinedButton.icon(
          onPressed: _showTap,
          icon: const Icon(Icons.touch_app),
          label: const Text('Tap'),
        ),
      ],
    );

    final labelCommit = Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 8,
      children: [
        ActionChip(
          tooltip: 'Edit song number',
          avatar: duplicate
              ? const Icon(Icons.warning_amber, color: Colors.amber)
              : null,
          label: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 200),
            child: Text(
              label.isEmpty
                  ? 'Number?'
                  : draft.title.isEmpty
                      ? 'Song $label'
                      : draft.pendingName,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          onPressed: _editShowLabel,
        ),
        FilledButton.icon(
          onPressed: draft.bpm == null || label.isEmpty ? null : _commitShowSong,
          icon: const Icon(Icons.add),
          label: const Text('Commit'),
        ),
      ],
    );

    Widget stepper(String name, VoidCallback down, VoidCallback up) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton.outlined(
              tooltip: '$name down',
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(down),
              icon: const Icon(Icons.remove),
            ),
            SizedBox(
              width: 56,
              child: Text(name,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey[400], fontSize: 13)),
            ),
            IconButton.outlined(
              tooltip: '$name up',
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(up),
              icon: const Icon(Icons.add),
            ),
          ],
        );

    // Adjust the number and letter before committing.
    final advanceRow = Column(
      children: [
        Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 16,
          children: [
            stepper('Number', () => draft.stepNumber(-1), () => draft.stepNumber(1)),
            stepper('Letter', () => draft.stepSuffix(-1), () => draft.stepSuffix(1)),
          ],
        ),
        Text(
          duplicate
              ? 'Already used'
              : songCountLabel(playlist.items.length),
          style: TextStyle(
              color: duplicate ? Colors.amber : Colors.grey[500], fontSize: 12),
        ),
      ],
    );

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
      child: SingleChildScrollView(
        child: landscape
            ? Row(
                children: [
                  _buildMetronomeCircle(context, playlist, currentItem, size: 112),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _buildNudgeRow(playlist),
                        const SizedBox(height: 8),
                        scaleSelector,
                        const SizedBox(height: 8),
                        captureTap,
                        const SizedBox(height: 8),
                        labelCommit,
                        const SizedBox(height: 4),
                        advanceRow,
                      ],
                    ),
                  ),
                ],
              )
            : Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _buildNudgeColumn(playlist, const [-1, -5]),
                      const SizedBox(width: 16),
                      _buildMetronomeCircle(context, playlist, currentItem),
                      const SizedBox(width: 16),
                      _buildNudgeColumn(playlist, const [1, 5]),
                    ],
                  ),
                  const SizedBox(height: 12),
                  scaleSelector,
                  const SizedBox(height: 12),
                  captureTap,
                  const SizedBox(height: 16),
                  labelCommit,
                  const SizedBox(height: 8),
                  advanceRow,
                ],
              ),
      ),
    );
  }

  /// Bottom (portrait) / right (landscape): metronome, song info and the
  /// pinned Previous/Next controls.
  Widget _buildControlsSection(
      BuildContext context, Playlist playlist, SetlistItem currentItem,
      {bool landscape = false}) {
    if (_mode == _ScreenMode.show) {
      return _buildShowControls(context, playlist, currentItem,
          landscape: landscape);
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
      child: Column(
        children: [
          // Metronome and song info scroll if they don't fit; the
          // song controls below stay pinned so Next is always reachable.
          Expanded(
            child: SingleChildScrollView(
              child: landscape
                  // Landscape: metronome on the left of the panel, nudges,
                  // song info and Capture beside it.
                  ? Row(
                      children: [
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildMetronomeCircle(context, playlist, currentItem,
                                size: 112),
                          ],
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _buildNudgeRow(playlist),
                              _buildSongInfo(context, playlist, currentItem),
                              _buildCaptureButton(playlist),
                            ],
                          ),
                        ),
                      ],
                    )
                  : Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        // Pulse Indicator, flanked by tempo nudge buttons
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            _buildNudgeColumn(playlist, const [-1, -5]),
                            const SizedBox(width: 16),
                            _buildMetronomeCircle(context, playlist, currentItem),
                            const SizedBox(width: 16),
                            _buildNudgeColumn(playlist, const [1, 5]),
                          ],
                        ),
                        const SizedBox(height: 12),
                        _buildCaptureButton(playlist),
                        const SizedBox(height: 8),
                        _buildSongInfo(context, playlist, currentItem),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 8),
          // Controls
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton.filledTonal(
                tooltip: 'Previous song',
                iconSize: 32,
                onPressed: playlist.items.isEmpty || _currentSetlistIndex == 0
                    ? null
                    : _previousSong,
                icon: const Icon(Icons.skip_previous),
              ),
              const SizedBox(width: 12),
              ElevatedButton.icon(
                onPressed: playlist.items.isEmpty ? null : _advanceSetlist,
                icon: Icon(
                    _isLastSong ? Icons.replay : Icons.skip_next,
                    size: 32),
                label: Text(
                  _isLastSong ? 'RESTART SET' : 'NEXT SONG',
                  style: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.bold),
                ),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(30),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class PlaylistEditScreen extends StatefulWidget {
  final Playlist playlist;
  final VoidCallback onChanged;

  const PlaylistEditScreen({
    super.key,
    required this.playlist,
    required this.onChanged,
  });

  @override
  State<PlaylistEditScreen> createState() => _PlaylistEditScreenState();
}

class _PlaylistEditScreenState extends State<PlaylistEditScreen> {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('Edit: ${widget.playlist.name}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.edit),
            onPressed: _showRenamePlaylistDialog,
          ),
          IconButton(
            icon: const Icon(Icons.add),
            onPressed: () => _showSongDialog(null, null),
          ),
        ],
      ),
      body: widget.playlist.items.isEmpty
          ? const Center(child: Text('No songs in this playlist. Tap + to add.'))
          : ReorderableListView.builder(
              itemCount: widget.playlist.items.length,
              onReorderItem: (oldIndex, newIndex) {
                setState(() {
                  final item = widget.playlist.items.removeAt(oldIndex);
                  widget.playlist.items.insert(newIndex, item);
                  widget.onChanged();
                });
              },
              itemBuilder: (context, index) {
                final song = widget.playlist.items[index];
                return ListTile(
                  key: ValueKey('${song.name}_${song.bpm}_$index'),
                  title: Text(song.name),
                  subtitle: Text([
                    '${song.bpm} BPM',
                    if (song.durationSeconds != null)
                      formatDuration(song.durationSeconds!),
                  ].join(' · ')),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.edit),
                        onPressed: () => _showSongDialog(index, song),
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete, color: Colors.redAccent),
                        onPressed: () {
                          final removed = widget.playlist.items[index];
                          setState(() {
                            widget.playlist.items.removeAt(index);
                            widget.onChanged();
                          });
                          ScaffoldMessenger.of(context)
                            ..hideCurrentSnackBar()
                            ..showSnackBar(SnackBar(
                              content: Text('Removed "${removed.name}"'),
                              persist: false,
                              duration: const Duration(seconds: 4),
                              action: SnackBarAction(
                                label: 'Undo',
                                onPressed: () {
                                  // Works even after leaving the editor.
                                  widget.playlist.items.insert(
                                      index.clamp(0, widget.playlist.items.length),
                                      removed);
                                  widget.onChanged();
                                  if (mounted) setState(() {});
                                },
                              ),
                            ));
                        },
                      ),
                      ReorderableDragStartListener(
                        index: index,
                        child: const Padding(
                          padding: EdgeInsets.only(left: 8.0, right: 8.0),
                          child: Icon(Icons.drag_handle),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }

  void _showRenamePlaylistDialog() {
    final controller = TextEditingController(text: widget.playlist.name);
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Rename Playlist'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Playlist Name'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () {
                final newName = controller.text.trim();
                if (newName.isNotEmpty) {
                  setState(() {
                    widget.playlist.name = newName;
                    widget.onChanged();
                  });
                }
                Navigator.pop(context);
              },
              child: const Text('Save'),
            ),
          ],
        );
      },
    );
  }

  void _showSongDialog(int? index, SetlistItem? currentSong) {
    final nameController = TextEditingController(text: currentSong?.name ?? '');
    final bpmController =
        TextEditingController(text: currentSong?.bpm.toString() ?? '120');
    final durationController = TextEditingController(
        text: currentSong?.durationSeconds == null
            ? ''
            : formatDuration(currentSong!.durationSeconds!));
    String? durationError;

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(builder: (context, setDialogState) {
          return AlertDialog(
            title: Text(currentSong == null ? 'Add Song' : 'Edit Song'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    decoration: const InputDecoration(labelText: 'Song Name'),
                    controller: nameController,
                    autofocus: true,
                    textCapitalization: TextCapitalization.words,
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          decoration: const InputDecoration(labelText: 'BPM'),
                          keyboardType: TextInputType.number,
                          controller: bpmController,
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: TextField(
                          decoration: InputDecoration(
                            labelText: 'Length',
                            hintText: 'm:ss, optional',
                            errorText: durationError,
                          ),
                          keyboardType: TextInputType.datetime,
                          controller: durationController,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () {
                  final durationText = durationController.text.trim();
                  final duration = parseDuration(durationText);
                  if (durationText.isNotEmpty && duration == null) {
                    setDialogState(() => durationError = 'Use m:ss, e.g. 3:45');
                    return;
                  }
                  final bpm = (int.tryParse(bpmController.text.trim()) ?? 120)
                      .clamp(30, 300);
                  var name = nameController.text.trim();
                  if (name.isEmpty) name = 'Unnamed Song';

                  setState(() {
                    if (currentSong == null) {
                      widget.playlist.items
                          .add(SetlistItem(name, bpm, durationSeconds: duration));
                    } else {
                      currentSong
                        ..name = name
                        ..bpm = bpm
                        ..durationSeconds = duration;
                    }
                    widget.onChanged();
                  });
                  Navigator.pop(context);
                },
                child: const Text('Save'),
              ),
            ],
          );
        });
      },
    );
  }
}
