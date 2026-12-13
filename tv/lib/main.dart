import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'extra_roots.dart';

const manifestUrl = 'https://llanger137.github.io/missions/manifest.json';

// Matches TV Timer's lock-screen fact panel: 15sp caps subject line over
// 24sp body text.
const accent = Color(0xFF8AB4FF);
const dim = Color(0xFF9AA0AE);
const badgeBlue = Color(0xFF2B6BE6);
// How long each picture stays up before the next one comes on by itself.
const dwell = Duration(minutes: 3);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // ESA's image server needs a root newer than this TV's store.
  SecurityContext.defaultContext
      .setTrustedCertificatesBytes(utf8.encode(extraRootsPem));
  // A TV has no touch; keep focus traditional as in the other TV apps.
  FocusManager.instance.highlightStrategy =
      FocusHighlightStrategy.alwaysTraditional;
  // Two or three full-HD pictures decoded at once is plenty.
  PaintingBinding.instance.imageCache.maximumSizeBytes = 80 << 20;
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const MissionsApp());
}

class MissionsApp extends StatelessWidget {
  const MissionsApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Missions',
    debugShowCheckedModeBanner: false,
    theme: ThemeData.dark(useMaterial3: true).copyWith(
      scaffoldBackgroundColor: Colors.black,
    ),
    home: const Viewer(),
  );
}

class Item {
  Item(this.json);
  final Map<String, dynamic> json;

  String get id => json['id'] as String;
  String get image => json['image'] as String;
  String get mission => (json['mission'] ?? '') as String;
  String get title => (json['title'] ?? '') as String;
  String get caption => (json['caption'] as String?) ?? title;
  // Until the pipeline has written one, the source's own description is
  // the closest thing to an adult caption.
  String get captionAdult =>
      (json['caption_adult'] as String?) ??
      (json['description'] as String?) ??
      caption;
  DateTime get date => DateTime.parse(json['date'] as String);
}

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];
String _day(DateTime d) => '${d.day} ${_months[d.month - 1]} ${d.year}';

const _captionChoices = ['For kids', 'Detailed, for adults'];

class Viewer extends StatefulWidget {
  const Viewer({super.key});
  @override
  State<Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<Viewer> {
  final _rng = Random();
  // Play order: a shuffle of the feed, unseen pictures first. Reaching the
  // end deals a fresh shuffle.
  List<Item> _deck = [];
  int _index = 0;
  String? _status = 'Loading…';
  Timer? _refresh;
  Timer? _advance;

  // Pictures this TV has shown before, kept between runs. Anything else is
  // new, and keeps its badge until the next lap of the deck.
  Set<String>? _seen;
  final _fresh = <String>{};

  bool _adult = false;
  bool _menu = false;
  int _menuSel = 0;

  @override
  void initState() {
    super.initState();
    _load();
    // The feed rebuilds every 3 h and the app may run for days.
    _refresh = Timer.periodic(const Duration(hours: 1), (_) => _fetch());
  }

  @override
  void dispose() {
    _refresh?.cancel();
    _advance?.cancel();
    super.dispose();
  }

  Future<File> _file(String name) async =>
      File('${(await getApplicationSupportDirectory()).path}/$name');

  List<Item> _parse(String body) {
    final d = jsonDecode(body) as Map<String, dynamic>;
    return [for (final j in d['items'] as List) Item(j as Map<String, dynamic>)];
  }

  Future<void> _load() async {
    try {
      final f = await _file('settings.json');
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        _adult = j['adult'] == true;
      }
    } catch (_) {}
    try {
      final f = await _file('seen.json');
      if (await f.exists()) {
        _seen = {
          for (final id in jsonDecode(await f.readAsString()) as List)
            id as String,
        };
      }
    } catch (_) {}
    // Show the last copy at once, then swap in the fresh one.
    try {
      final f = await _file('manifest.json');
      if (await f.exists()) _show(_parse(await f.readAsString()));
    } catch (_) {}
    await _fetch();
  }

  Future<void> _fetch() async {
    try {
      final r = await http
          .get(Uri.parse(manifestUrl))
          .timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) throw HttpException('HTTP ${r.statusCode}');
      final body = utf8.decode(r.bodyBytes);
      _show(_parse(body));
      unawaited((await _file('manifest.json')).writeAsString(body));
    } catch (e) {
      if (_deck.isEmpty && mounted) {
        setState(() => _status = 'Couldn\'t reach the feed.');
      }
    }
  }

  List<Item> _shuffled(Iterable<Item> items) {
    final seen = _seen!;
    return [
      ...items.where((i) => !seen.contains(i.id)).toList()..shuffle(_rng),
      ...items.where((i) => seen.contains(i.id)).toList()..shuffle(_rng),
    ];
  }

  void _show(List<Item> items) {
    if (items.isEmpty || !mounted) return;
    // First run: everything already in the feed counts as seen, so only
    // pictures that arrive later are badged.
    if (_seen == null) {
      _seen = {for (final i in items) i.id};
      _saveSeen(items);
    }
    final byId = {for (final i in items) i.id: i};
    // Keep what's been shown this lap (refreshed from the new copy), stay
    // on the current picture, and re-deal the rest with new ones next.
    final played = _deck.isEmpty
        ? <Item>[]
        : [
            for (final i in _deck.take(_index + 1))
              if (byId[i.id] != null) byId[i.id]!,
          ];
    final playedIds = {for (final i in played) i.id};
    final rest = _shuffled(items.where((i) => !playedIds.contains(i.id)));
    setState(() {
      _deck = [...played, ...rest];
      _index = played.isEmpty ? 0 : played.length - 1;
      _status = null;
    });
    _arrive();
  }

  // Called whenever a picture comes on screen.
  void _arrive() {
    // A full dwell for every picture, whether it came on by itself or by
    // the remote. The settings panel holds the slideshow.
    _advance?.cancel();
    _advance = Timer(dwell, () => _menu ? _arrive() : _step(1));
    final it = _deck[_index];
    if (!_seen!.contains(it.id)) {
      _seen!.add(it.id);
      _fresh.add(it.id);
      _saveSeen(_deck);
    }
    _precacheAround();
  }

  Future<void> _saveSeen(List<Item> current) async {
    // Forget pictures that have left the feed.
    final ids = {for (final i in current) i.id};
    try {
      await (await _file('seen.json'))
          .writeAsString(jsonEncode(_seen!.where(ids.contains).toList()));
    } catch (_) {}
  }

  Future<void> _saveSettings() async {
    try {
      await (await _file('settings.json'))
          .writeAsString(jsonEncode({'adult': _adult}));
    } catch (_) {}
  }

  ImageProvider _provider(Item it) {
    final size = MediaQuery.of(context).size * MediaQuery.of(context).devicePixelRatio;
    // Decode at screen size, not source size (HiRISE is 2560 px, some
    // NASA PNGs are bigger).
    return ResizeImage(
      NetworkImage(it.image),
      width: size.width.round(),
      height: size.height.round(),
      policy: ResizeImagePolicy.fit,
    );
  }

  void _precacheAround() {
    for (final i in [_index + 1, _index + 2, _index - 1]) {
      if (i >= 0 && i < _deck.length) {
        precacheImage(_provider(_deck[i]), context, onError: (_, _) {});
      }
    }
  }

  void _step(int by) {
    if (_deck.isEmpty) return;
    final next = _index + by;
    if (next < 0) return;
    setState(() {
      if (next < _deck.length) {
        _index = next;
      } else {
        // New lap: a fresh shuffle that doesn't repeat the last picture.
        final last = _deck[_index];
        final deck = _shuffled(_deck.where((i) => i.id != last.id));
        _deck = [...deck, last];
        _index = 0;
        _fresh.clear();
      }
    });
    _arrive();
  }

  void _openMenu() => setState(() {
    _menu = true;
    _menuSel = _adult ? 1 : 0;
  });

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final down = e is KeyDownEvent;
    final k = e.logicalKey;
    final ok = k == LogicalKeyboardKey.select || k == LogicalKeyboardKey.enter;
    if (_menu) {
      if (k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.arrowDown) {
        if (down) setState(() => _menuSel = 1 - _menuSel);
        return KeyEventResult.handled;
      }
      if (ok) {
        if (down) {
          setState(() {
            _adult = _menuSel == 1;
            _menu = false;
          });
          _saveSettings();
        }
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowLeft ||
          k == LogicalKeyboardKey.arrowRight) {
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (ok) {
      if (down && _deck.isNotEmpty) _openMenu();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowRight ||
        k == LogicalKeyboardKey.arrowDown ||
        k == LogicalKeyboardKey.mediaFastForward) {
      if (down) _step(1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowLeft ||
        k == LogicalKeyboardKey.arrowUp ||
        k == LogicalKeyboardKey.mediaRewind) {
      if (down) _step(-1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Back closes the settings panel before it leaves the app.
      canPop: !_menu,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _menu = false);
      },
      child: Scaffold(
        body: Focus(
          autofocus: true,
          onKeyEvent: _onKey,
          child: _deck.isEmpty
              ? Center(
                  child: Text(_status ?? '',
                      style: const TextStyle(fontSize: 24, color: dim)))
              : Stack(
                  fit: StackFit.expand,
                  children: [
                    _page(_deck[_index]),
                    if (_menu) _settings(),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _page(Item it) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 350),
            child: Image(
              key: ValueKey(it.id),
              image: _provider(it),
              fit: BoxFit.contain,
              gaplessPlayback: true,
              frameBuilder: (_, child, frame, sync) => sync || frame != null
                  ? child
                  : const Center(
                      child: SizedBox(
                        width: 32,
                        height: 32,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: dim),
                      ),
                    ),
              errorBuilder: (_, _, _) => const Center(
                child: Text('This picture didn\'t load.',
                    style: TextStyle(fontSize: 22, color: dim)),
              ),
            ),
          ),
        ),
        _bar(it),
      ],
    );
  }

  Widget _bar(Item it) {
    return Container(
      color: Colors.black,
      padding: const EdgeInsets.fromLTRB(48, 14, 48, 22),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${it.mission} · ${_day(it.date)}'.toUpperCase(),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 15 * 0.12,
                    color: accent,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  _adult ? it.captionAdult : it.caption,
                  maxLines: _adult ? 5 : 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: _adult ? 20 : 24,
                    height: 1.3,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          ),
          if (_fresh.contains(it.id))
            Container(
              margin: const EdgeInsets.only(left: 24, bottom: 4),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
              decoration: BoxDecoration(
                color: badgeBlue,
                borderRadius: BorderRadius.circular(999),
              ),
              child: const Text(
                'New',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _settings() {
    return ColoredBox(
      color: Colors.black54,
      child: Center(
        child: Container(
          width: 420,
          padding: const EdgeInsets.fromLTRB(32, 24, 32, 28),
          decoration: BoxDecoration(
            color: const Color(0xFF15171C),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'CAPTIONS',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 15 * 0.12,
                  color: accent,
                ),
              ),
              const SizedBox(height: 14),
              for (var i = 0; i < _captionChoices.length; i++)
                Container(
                  margin: const EdgeInsets.only(top: 8),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                  decoration: BoxDecoration(
                    color: i == _menuSel ? accent : Colors.transparent,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _captionChoices[i],
                          style: TextStyle(
                            fontSize: 22,
                            color: i == _menuSel ? Colors.black : Colors.white,
                          ),
                        ),
                      ),
                      if ((i == 1) == _adult)
                        Icon(Icons.check,
                            size: 22,
                            color: i == _menuSel ? Colors.black : dim),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
