import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

const dataUrl =
    'https://raw.githubusercontent.com/Myp3uk23/city-data/refs/heads/main/places.json';

/// Как часто ходить за новыми данными.
/// 5 минут для тестов; перед релизом вернуть Duration(hours: 12).
const refreshInterval = Duration(minutes: 5);

void main() => runApp(const ChevauApp());

class ChevauApp extends StatelessWidget {
  const ChevauApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'ЧеВау',
        theme: ThemeData(colorSchemeSeed: Colors.teal),
        darkTheme: ThemeData(
          colorSchemeSeed: Colors.teal,
          brightness: Brightness.dark,
        ),
        themeMode: ThemeMode.system,
        home: const HomeScreen(),
      );
}

class News {
  News(this.title, this.date, this.body, {this.image});
  final String title, date, body;
  final String? image;
}

class Place {
  Place(this.name, this.point, this.description, {this.image});
  final String name, description;
  final String? image;
  final LatLng point;
}

class CityData {
  CityData(this.news, this.places);
  final List<News> news;
  final List<Place> places;

  /// Бросает исключение, если это не JSON нужного вида.
  /// Отдельные битые записи пропускаются.
  factory CityData.parse(String source) {
    final json = jsonDecode(source) as Map<String, dynamic>;
    String text(Object? v) => v?.toString() ?? '';

    String? imageUrl(Object? v) {
      final url = text(v).trim();
      return url.isEmpty ? null : url;
    }

    final news = [
      for (final n in (json['news'] as List).whereType<Map>())
        News(text(n['title']), text(n['date']), text(n['body']),
            image: imageUrl(n['image'])),
    ]..sort((a, b) => b.date.compareTo(a.date));

    final places = <Place>[];
    for (final p in (json['places'] as List).whereType<Map>()) {
      final lat = double.tryParse(text(p['lat']));
      final lon = double.tryParse(text(p['lon']));
      if (lat == null || lon == null || lat.abs() > 90 || lon.abs() > 180) {
        continue;
      }
      places.add(Place(
          text(p['name']), LatLng(lat, lon), text(p['description']),
          image: imageUrl(p['image'])));
    }
    return CityData(news, places);
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  static const _cacheKey = 'city_json';
  static const _timeKey = 'city_fetched_at';

  CityData? _data;
  DateTime? _fetchedAt;
  bool _loading = false;
  bool _failed = false;
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Приложение могло долго висеть в фоне.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _load();
  }

  /// force: true — загрузить сейчас, не дожидаясь refreshInterval.
  Future<void> _load({bool force = false}) async {
    if (_loading) return;
    setState(() => _loading = true);
    final prefs = await SharedPreferences.getInstance();

    // 1. Сразу показываем кэш.
    final cached = prefs.getString(_cacheKey);
    if (_data == null && cached != null) {
      try {
        _data = CityData.parse(cached);
        _fetchedAt =
            DateTime.fromMillisecondsSinceEpoch(prefs.getInt(_timeKey) ?? 0);
      } catch (_) {
        await prefs.remove(_cacheKey);
      }
    }
    if (mounted) setState(() {});

    // 2. Идём в сеть, только если кэша нет или он устарел.
    final age = _fetchedAt == null
        ? null
        : DateTime.now().difference(_fetchedAt!);
    if (force || age == null || age.isNegative || age >= refreshInterval) {
      try {
        final response = await http
            .get(Uri.parse(dataUrl))
            .timeout(const Duration(seconds: 15));
        if (response.statusCode != 200) {
          throw Exception('HTTP ${response.statusCode}');
        }
        final body = utf8.decode(response.bodyBytes);
        _data = CityData.parse(body); // сначала проверяем, потом кэшируем
        _fetchedAt = DateTime.now();
        _failed = false;
        await prefs.setString(_cacheKey, body);
        await prefs.setInt(_timeKey, _fetchedAt!.millisecondsSinceEpoch);
      } catch (e) {
        debugPrint('Ошибка загрузки: $e');
        _failed = true;
      }
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('ЧеВау'),
        actions: [
          IconButton(
            tooltip: 'Обновить',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : () => _load(force: true),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_loading) const LinearProgressIndicator(),
          if (_failed && _data != null)
            const ListTile(
              leading: Icon(Icons.cloud_off),
              title: Text('Не удалось обновить. Показаны сохранённые данные.'),
            ),
          Expanded(
            child: IndexedStack(
              index: _tab,
              children: [
                _needData((d) => NewsTab(d.news)),
                _needData((d) => MapTab(d.places)),
                const AboutTab(),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _tab,
        onTap: (i) => setState(() => _tab = i),
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.article), label: 'Новости'),
          BottomNavigationBarItem(icon: Icon(Icons.map), label: 'Карта'),
          BottomNavigationBarItem(icon: Icon(Icons.info), label: 'О городе'),
        ],
      ),
    );
  }

  Widget _needData(Widget Function(CityData) builder) {
    if (_data != null) return builder(_data!);
    if (_loading) return const Center(child: Text('Загрузка…'));
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('Нет данных. Проверьте интернет.'),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: () => _load(force: true),
            child: const Text('Повторить'),
          ),
        ],
      ),
    );
  }
}

class RemoteImage extends StatelessWidget {
  const RemoteImage(this.url, {super.key});
  final String url;

  @override
  Widget build(BuildContext context) => Image.network(
        url,
        fit: BoxFit.cover,
        height: 180,
        width: double.infinity,
        errorBuilder: (_, __, ___) => const SizedBox(),
      );
}

class NewsTab extends StatelessWidget {
  const NewsTab(this.news, {super.key});
  final List<News> news;

  @override
  Widget build(BuildContext context) {
    if (news.isEmpty) return const Center(child: Text('Новостей пока нет'));
    return ListView.builder(
      padding: const EdgeInsets.all(8),
      itemCount: news.length,
      itemBuilder: (context, i) {
        final n = news[i];
        final image = n.image;
        return Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              if (image != null && image.isNotEmpty) RemoteImage(image),
              ListTile(
                title: Text(n.title),
                subtitle: Text('${n.date}\n\n${n.body}'),
              ),
            ],
          ),
        );
      },
    );
  }
}

class MapTab extends StatelessWidget {
  const MapTab(this.places, {super.key});
  final List<Place> places;

  Future<void> _open(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);

  void _showPlace(BuildContext context, Place p) {
    final image = p.image;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (image != null && image.isNotEmpty) RemoteImage(image),
              ListTile(
                title: Text(p.name),
                subtitle: Text(p.description),
                trailing: IconButton(
                  tooltip: 'Открыть на OpenStreetMap',
                  icon: const Icon(Icons.open_in_new),
                  onPressed: () =>
                      _open(Uri.https('www.openstreetmap.org', '/', {
                    'mlat': '${p.point.latitude}',
                    'mlon': '${p.point.longitude}',
                  })),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FlutterMap(
      options: MapOptions(
        initialCenter: places.isEmpty
            ? const LatLng(55.7558, 37.6173)
            : places.first.point,
        initialZoom: 13,
      ),
      children: [
        TileLayer(
          urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
          // Требование OSM: замените на applicationId вашего приложения.
          userAgentPackageName: 'com.example.chevau',
          // Затемняем тайлы в тёмной теме.
          tileBuilder: Theme.of(context).brightness == Brightness.dark
              ? darkModeTileBuilder
              : null,
        ),
        MarkerLayer(
          markers: [
            for (final p in places)
              Marker(
                point: p.point,
                width: 48,
                height: 48,
                alignment: Alignment.topCenter,
                child: GestureDetector(
                  onTap: () => _showPlace(context, p),
                  child: const Icon(Icons.location_pin,
                      size: 48, color: Colors.red),
                ),
              ),
          ],
        ),
        SimpleAttributionWidget(
          source: const Text('OpenStreetMap contributors'),
          onTap: () =>
              _open(Uri.parse('https://www.openstreetmap.org/copyright')),
        ),
      ],
    );
  }
}

class AboutTab extends StatelessWidget {
  const AboutTab({super.key});

  @override
  Widget build(BuildContext context) => const SingleChildScrollView(
        padding: EdgeInsets.all(16),
        child: Text(
          'Здесь будет рассказ о городе: история, достопримечательности '
          'и полезная информация для жителей и гостей.',
          style: TextStyle(fontSize: 16, height: 1.5),
        ),
      );
}
