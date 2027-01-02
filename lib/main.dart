import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crop_your_image/crop_your_image.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:latlong2/latlong.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

const dataUrl =
    'https://raw.githubusercontent.com/Myp3uk23/city-data/refs/heads/main/places.json';

/// Как часто ходить за новыми данными.
/// 5 минут для тестов; перед релизом вернуть Duration(hours: 12).
const refreshInterval = Duration(minutes: 5);

const maxMedia = 5; // фото и видео в одной новости
const releaseUrl =
    'https://github.com/Myp3uk23/my-city-app/releases/latest/download';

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
  News(this.title, this.date, this.body,
      {this.images = const [], this.videos = const []});
  final String title, date, body;
  final List<String> images, videos;

  DateTime? get publishedAt {
    final d = DateTime.tryParse(date);
    return d != null && d.isUtc ? d.toLocal() : d;
  }

  /// «27 декабря 2026, 12:30»
  String get formattedDate {
    final d = publishedAt;
    if (d == null) return date;
    const months = [
      'января', 'февраля', 'марта', 'апреля', 'мая', 'июня',
      'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря',
    ];
    final day = '${d.day} ${months[d.month - 1]} ${d.year}';
    if (!date.contains(':')) return day; // дата без времени
    String two(int n) => n.toString().padLeft(2, '0');
    return '$day, ${two(d.hour)}:${two(d.minute)}';
  }
}

class Place {
  Place(this.name, this.point, this.description, {this.image});
  final String name, description;
  final String? image;
  final LatLng point;
}

class CityData {
  CityData(this.news, this.places, {this.cityImage, this.version = 0});
  final int version;
  final String? cityImage;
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

    // Новый массив или старое одиночное поле.
    List<String> urls(Map n, String plural, String single) {
      final value = n[plural];
      final raw = value is List ? value : [n[single]];
      return raw.map(imageUrl).whereType<String>().take(maxMedia).toList();
    }

    final news = [
      for (final n in (json['news'] as List).whereType<Map>())
        News(text(n['title']), text(n['date']), text(n['body']),
            images: urls(n, 'images', 'image'),
            videos: urls(n, 'videos', 'video')),
    ];
    // Новые сверху; записи без распознанной даты — в конце.
    final oldest = DateTime.fromMillisecondsSinceEpoch(0);
    news.sort((a, b) =>
        (b.publishedAt ?? oldest).compareTo(a.publishedAt ?? oldest));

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
    return CityData(news, places,
        cityImage: imageUrl(json['cityImage']),
        version: int.tryParse(text(json['version'])) ?? 0);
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
        final fresh = CityData.parse(body); // сначала проверяем
        _failed = false;
        // Сразу после публикации GitHub может отдавать старую копию файла.
        final stale = fresh.version < _publishedVersion &&
            DateTime.now().isBefore(_publishedUntil!);
        if (!stale) {
          _data = fresh;
          _fetchedAt = DateTime.now();
          await prefs.setString(_cacheKey, body);
          await prefs.setInt(_timeKey, _fetchedAt!.millisecondsSinceEpoch);
        }
      } catch (e) {
        debugPrint('Ошибка загрузки: $e');
        _failed = true;
      }
    }
    if (mounted) setState(() => _loading = false);
  }

  bool _updating = false;
  bool _publishOpen = false;
  bool _detailOpen = false;

  Future<void> _openNews(List<News> news, int index) async {
    setState(() => _detailOpen = true); // ставит видео в ленте на паузу
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        // Копия списка: фоновое обновление не собьёт порядок.
        builder: (_) => NewsDetailScreen(List.of(news), initialIndex: index),
      ),
    );
    if (mounted) setState(() => _detailOpen = false);
  }
  int _publishedVersion = 0;
  DateTime? _publishedUntil;

  Future<void> _openPublish() async {
    setState(() => _publishOpen = true); // ставит видео в ленте на паузу
    final body = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const PublishScreen()),
    );
    if (!mounted) return;
    setState(() => _publishOpen = false);
    if (body == null) return;
    _message('Новость опубликована');

    // Показываем отправленный файл сразу и кладём его в кэш.
    final data = CityData.parse(body);
    _publishedVersion = data.version;
    _publishedUntil = DateTime.now().add(const Duration(minutes: 10));
    setState(() {
      _data = data;
      _fetchedAt = DateTime.now();
      _tab = 0;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_cacheKey, body);
    await prefs.setInt(_timeKey, _fetchedAt!.millisecondsSinceEpoch);
    if (mounted) await _load(force: true);
  }

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _updateApp() async {
    if (_updating) return;
    _updating = true;
    try {
      _message('Проверяем обновления…');
      final info = await PackageInfo.fromPlatform();
      final response = await http
          .get(Uri.parse('$releaseUrl/version.txt'))
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      final latest = int.parse(response.body.trim());
      if (latest <= int.parse(info.buildNumber)) {
        _message('У вас последняя версия');
        return;
      }

      // Разрешение спрашиваем до скачивания, чтобы не тратить трафик зря.
      if (!await Permission.requestInstallPackages.request().isGranted) {
        _message('Разрешите установку из этого источника и нажмите ещё раз');
        return;
      }

      final apk = await _downloadApk(latest);
      final result = await OpenFilex.open(
        apk.path,
        type: 'application/vnd.android.package-archive',
      );
      if (result.type != ResultType.done) {
        debugPrint('Установка: ${result.message}');
        _message('Не удалось запустить установку');
      }
    } on SocketException {
      _message('Нет связи с сервером. Проверьте интернет.');
    } on http.ClientException {
      _message('Нет связи с сервером. Проверьте интернет.');
    } on TimeoutException {
      _message('Сервер долго не отвечает. Попробуйте позже.');
    } on HttpException catch (e) {
      _message('Обновление недоступно (${e.message})');
    } catch (e) {
      debugPrint('Ошибка обновления: $e');
      _message('Не удалось обновить приложение');
    } finally {
      _updating = false;
    }
  }

  /// Скачивает APK во временную папку, показывая окно с прогрессом.
  Future<File> _downloadApk(int version) async {
    if (!mounted) throw StateError('Экран закрыт');
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    final progress = ValueNotifier<double?>(null);
    final navigator = Navigator.of(context, rootNavigator: true);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('Загрузка обновления'),
          content: ValueListenableBuilder<double?>(
            valueListenable: progress,
            builder: (_, value, __) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                LinearProgressIndicator(value: value),
                const SizedBox(height: 12),
                Text(value == null ? 'Подождите…' : '${(value * 100).floor()}%'),
              ],
            ),
          ),
        ),
      ),
    );

    final client = http.Client();
    IOSink? sink;
    try {
      final dir = await getTemporaryDirectory();
      final response = await client
          .send(http.Request('GET', Uri.parse('$releaseUrl/app-release.apk')))
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      final total = response.contentLength ?? 0;
      final file = File('${dir.path}/chevau-$version.apk');
      sink = file.openWrite();
      var received = 0;
      // Таймаут срабатывает, если данные перестали приходить.
      await sink.addStream(
        response.stream.timeout(const Duration(seconds: 30)).map((chunk) {
          received += chunk.length;
          if (total > 0) progress.value = (received / total).clamp(0.0, 1.0);
          return chunk;
        }),
      );
      await sink.close();
      sink = null;
      if (total > 0 && received != total) {
        throw const HttpException('файл скачан не полностью');
      }
      return file;
    } finally {
      // При ошибке закрываем файл, не подменяя исходное исключение.
      await sink?.close().catchError((_) {});
      client.close();
      navigator.pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      drawer: Drawer(
        width: 235,
        child: Builder(
          builder: (drawerContext) => ListView(
            padding: EdgeInsets.zero,
            children: [
              const DrawerHeader(
                child: Text('ЧеВау', style: TextStyle(fontSize: 24)),
              ),
              ListTile(
                leading: const Icon(Icons.system_update),
                title: const Text('Обновить приложение'),
                onTap: () {
                  Navigator.pop(drawerContext);
                  _updateApp();
                },
              ),
              ListTile(
                leading: const Icon(Icons.add_circle_outline),
                title: const Text('Опубликовать новость'),
                onTap: () {
                  Navigator.pop(drawerContext);
                  _openPublish();
                },
              ),
              const ListTile(
                leading: Icon(Icons.favorite),
                title: Text('Любимые места'),
                subtitle: Text('В разработке'),
                enabled: false,
              ),
              ListTile(
                leading: const Icon(Icons.settings),
                title: const Text('Настройки'),
                subtitle: const Text('В разработке'),
                enabled: false,
              ),
            ],
          ),
        ),
      ),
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
                _needData((d) => NewsTab(
                      d.news,
                      active: _tab == 0 && !_publishOpen && !_detailOpen,
                      onOpen: (i) => _openNews(d.news, i),
                    )),
                _needData((d) => MapTab(d.places)),
                AboutTab(imageUrl: _data?.cityImage),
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

const contentsUrl =
    'https://api.github.com/repos/Myp3uk23/city-data/contents/places.json';

/// Ошибка с готовым текстом для пользователя.
class PublishError implements Exception {
  const PublishError(this.message);
  final String message;
}

void checkGitHub(http.Response response) {
  final code = response.statusCode;
  if (code == 200 || code == 201) return;
  throw PublishError(switch (code) {
    401 || 403 || 404 => 'Неверный токен или нет прав',
    409 => 'Файл изменился, попробуйте ещё раз',
    413 => 'Фото слишком большое',
    _ => 'GitHub вернул ошибку $code',
  });
}

const maxPhotoBytes = 5 * 1024 * 1024;

/// Загружает фото в папку news и возвращает прямую ссылку на него.
Future<String> uploadPhoto(String token, Uint8List bytes, int index) async {
  if (bytes.length > maxPhotoBytes) {
    throw const PublishError('Фото слишком большое, выберите другое');
  }
  final name = 'img_${DateTime.now().millisecondsSinceEpoch}_$index.jpg';
  final uri = Uri.parse(
      'https://api.github.com/repos/Myp3uk23/city-data/contents/news/$name');
  try {
    final response = await http
        .put(uri,
            headers: {
              'Authorization': 'Bearer $token',
              'Accept': 'application/vnd.github+json',
            },
            body: jsonEncode({
              'message': 'Upload image from app',
              'content': base64Encode(bytes),
            }))
        .timeout(const Duration(seconds: 60));
    checkGitHub(response);
    final json = jsonDecode(utf8.decode(response.bodyBytes));
    return json['content']['download_url'] as String;
  } on TimeoutException {
    throw const PublishError(
        'Фото загружается слишком долго. Проверьте интернет и повторите.');
  }
}

/// Добавляет новость в places.json и возвращает новое содержимое файла.
/// Токен используется только в заголовках, не сохраняется и не логируется.
Future<String> publishNews(String token, Map<String, Object> item) async {
  final uri = Uri.parse(contentsUrl);
  final headers = {
    'Authorization': 'Bearer $token',
    'Accept': 'application/vnd.github+json',
  };
  const timeout = Duration(seconds: 20);
  final got = await http.get(uri, headers: headers).timeout(timeout);
  checkGitHub(got);
  final file = jsonDecode(utf8.decode(got.bodyBytes)) as Map<String, dynamic>;
  final encoded = (file['content'] as String).replaceAll(RegExp(r'\s'), '');
  final json =
      jsonDecode(utf8.decode(base64Decode(encoded))) as Map<String, dynamic>;

  (json['news'] as List).insert(0, item);
  json['version'] = (int.tryParse('${json['version']}') ?? 0) + 1;
  final updated = const JsonEncoder.withIndent('  ').convert(json);

  final put = await http
      .put(uri,
          headers: headers,
          body: jsonEncode({
            'message': 'Publish news from app',
            'content': base64Encode(utf8.encode(updated)),
            'sha': file['sha'],
          }))
      .timeout(timeout);
  checkGitHub(put);
  return updated;
}

typedef PhotoJob = ({Uint8List bytes, int maxSide, int quality});

/// Поворачивает по EXIF, уменьшает, убирает метаданные и кодирует в JPEG.
/// Запускается через compute, чтобы не подвешивать интерфейс.
Uint8List preparePhoto(PhotoJob job) {
  var picture = img.decodeImage(job.bytes);
  if (picture == null) throw const FormatException('Неизвестный формат фото');
  picture = img.bakeOrientation(picture);
  if (picture.width > job.maxSide || picture.height > job.maxSide) {
    final landscape = picture.width >= picture.height;
    picture = img.copyResize(
      picture,
      width: landscape ? job.maxSide : null,
      height: landscape ? null : job.maxSide,
      interpolation: img.Interpolation.average,
    );
  }
  if (picture.hasAlpha) {
    // В JPEG нет прозрачности: подкладываем белый фон.
    final white = img.Image(width: picture.width, height: picture.height);
    img.fill(white, color: img.ColorRgb8(255, 255, 255));
    picture = img.compositeImage(white, picture);
  }
  picture.exif = img.ExifData(); // в том числе место съёмки
  return img.encodeJpg(picture, quality: job.quality);
}

/// Возвращает обрезанное или исходное фото; null — отмена.
class CropScreen extends StatefulWidget {
  const CropScreen(this.image, {super.key});
  final Uint8List image;

  @override
  State<CropScreen> createState() => _CropScreenState();
}

class _CropScreenState extends State<CropScreen> {
  static const _ratios = <String, double?>{
    '16:9': 16 / 9,
    '4:3': 4 / 3,
    '1:1': 1,
    'Свободно': null,
  };

  CropController _controller = CropController();
  String _ratio = '16:9';
  CropStatus _status = CropStatus.loading;

  void _reset() => setState(() {
        _controller = CropController();
        _ratio = '16:9';
        _status = CropStatus.loading;
      });

  void _onCropped(CropResult result) {
    if (!mounted) return;
    if (result is CropSuccess) {
      Navigator.of(context).pop(result.croppedImage);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось обрезать фото')),
      );
      _reset();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ready = _status == CropStatus.ready;
    final cropping = _status == CropStatus.cropping;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Обрезка фото'),
        actions: [
          TextButton(
            onPressed: cropping ? null : _reset,
            child: const Text('Сбросить'),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Crop(
                key: ObjectKey(_controller),
                image: widget.image,
                controller: _controller,
                aspectRatio: 16 / 9,
                interactive: true,
                baseColor: Colors.black,
                onCropped: _onCropped,
                // Статус может прийти во время построения кадра.
                onStatusChanged: (status) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) setState(() => _status = status);
                  });
                  WidgetsBinding.instance.ensureVisualUpdate();
                },
              ),
            ),
            if (cropping) const LinearProgressIndicator(),
            Wrap(
              spacing: 8,
              children: [
                for (final entry in _ratios.entries)
                  ChoiceChip(
                    label: Text(entry.key),
                    selected: _ratio == entry.key,
                    onSelected: ready
                        ? (_) {
                            setState(() => _ratio = entry.key);
                            _controller.aspectRatio = entry.value;
                          }
                        : null,
                  ),
              ],
            ),
            TextButton(
              onPressed: cropping
                  ? null
                  : () => Navigator.of(context).pop(widget.image),
              child: const Text('Пропустить обрезку'),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                OutlinedButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Отмена'),
                ),
                FilledButton(
                  onPressed: ready ? () => _controller.crop() : null,
                  child: const Text('Готово'),
                ),
              ],
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

/// Фото в форме: байты из галереи и/или готовая ссылка.
class Photo {
  Photo({this.bytes, this.url});
  final Uint8List? bytes;
  String? url; // у фото из галереи появляется после загрузки
}

class PublishScreen extends StatefulWidget {
  const PublishScreen({super.key});

  @override
  State<PublishScreen> createState() => _PublishScreenState();
}

class _PublishScreenState extends State<PublishScreen> {
  final _formKey = GlobalKey<FormState>();
  final _title = TextEditingController();
  final _body = TextEditingController();
  final _image = TextEditingController();
  final _videos = <TextEditingController>[];
  final _token = TextEditingController();
  bool _busy = false;
  bool _picking = false;
  String? _error;
  final _photos = <Photo>[];

  Future<void> _pickPhoto() async {
    if (_picking || _photos.length >= maxMedia) return;
    setState(() => _picking = true);
    try {
      final picked = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 2400, // запас качества для обрезки
        maxHeight: 2400,
        imageQuality: 95,
      );
      if (picked == null) return;
      final source = await compute(preparePhoto,
          (bytes: await picked.readAsBytes(), maxSide: 2400, quality: 95));
      if (!mounted) return;
      final cropped = await Navigator.of(context).push<Uint8List>(
        MaterialPageRoute(builder: (_) => CropScreen(source)),
      );
      if (cropped == null) return; // отмена: прежнее фото остаётся
      final result = await compute(
          preparePhoto, (bytes: cropped, maxSide: 1200, quality: 80));
      if (mounted) {
        setState(() {
          _photos.add(Photo(bytes: result));
          _error = null;
        });
      }
    } catch (e) {
      debugPrint('Ошибка выбора фото: $e');
      if (mounted) setState(() => _error = 'Не удалось открыть фото');
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  void _addLink() {
    final url = _image.text.trim();
    if (_photos.length >= maxMedia) {
      setState(() => _error = 'Можно добавить не больше $maxMedia фото');
    } else if (!url.startsWith('https://')) {
      setState(() => _error = 'Ссылка должна начинаться с https://');
    } else {
      setState(() {
        _photos.add(Photo(url: url));
        _image.clear();
        _error = null;
      });
    }
  }

  void _removeVideo(TextEditingController c) {
    setState(() => _videos.remove(c));
    WidgetsBinding.instance.addPostFrameCallback((_) => c.dispose());
  }

  List<Widget> _mediaSection() {
    final locked = _busy || _picking;
    final full = _photos.length >= maxMedia;
    return [
      Text('Фото: ${_photos.length} из $maxMedia'),
      for (final photo in _photos)
        Padding(
          key: ObjectKey(photo),
          padding: const EdgeInsets.only(top: 8),
          child: Stack(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: photo.bytes != null
                      ? Image.memory(photo.bytes!, fit: BoxFit.cover)
                      : Image.network(
                          photo.url!,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) =>
                              const Center(child: Text('Нет превью')),
                        ),
                ),
              ),
              Positioned(
                top: 4,
                right: 4,
                child: IconButton.filledTonal(
                  tooltip: 'Удалить фото',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: locked
                      ? null
                      : () => setState(() => _photos.remove(photo)),
                ),
              ),
            ],
          ),
        ),
      const SizedBox(height: 8),
      if (_picking) const LinearProgressIndicator(),
      OutlinedButton.icon(
        onPressed: locked || full ? null : _pickPhoto,
        icon: const Icon(Icons.photo_library),
        label: const Text('Добавить фото'),
      ),
      const SizedBox(height: 8),
      _field(_image, 'Ссылка на картинку', link: true),
      TextButton(
        onPressed: locked || full ? null : _addLink,
        child: const Text('Добавить по ссылке'),
      ),
      for (final c in _videos)
        Row(
          key: ObjectKey(c),
          children: [
            Expanded(child: _field(c, 'Ссылка на видео', link: true)),
            IconButton(
              tooltip: 'Удалить видео',
              icon: const Icon(Icons.delete_outline),
              onPressed: _busy ? null : () => _removeVideo(c),
            ),
          ],
        ),
      OutlinedButton.icon(
        onPressed: _busy || _videos.length >= maxMedia
            ? null
            : () => setState(() => _videos.add(TextEditingController())),
        icon: const Icon(Icons.video_call),
        label: const Text('Добавить видео'),
      ),
      const SizedBox(height: 12),
    ];
  }

  @override
  void dispose() {
    for (final c in [_title, _body, _image, _token, ..._videos]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _publish() async {
    if (_busy || _picking || !_formKey.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    // Ссылка введена, но кнопку «Добавить по ссылке» не нажали.
    if (_image.text.trim().isNotEmpty) _addLink();
    final videos = _videos
        .map((c) => c.text.trim())
        .where((v) => v.isNotEmpty)
        .toList();
    if (_image.text.trim().isNotEmpty ||
        _photos.length > maxMedia ||
        videos.length > maxMedia) {
      setState(() {
        _busy = false;
        _error = 'Не больше $maxMedia фото и $maxMedia видео';
      });
      return;
    }
    try {
      final token = _token.text.trim();
      final images = <String>[];
      // По очереди: параллельные коммиты в GitHub конфликтуют.
      for (var i = 0; i < _photos.length; i++) {
        final photo = _photos[i];
        images.add(photo.url ??= await uploadPhoto(token, photo.bytes!, i));
      }
      final updated = await publishNews(token, {
        'title': _title.text.trim(),
        'date': DateTime.now().toIso8601String().substring(0, 19),
        'body': _body.text.trim(),
        if (images.isNotEmpty) 'images': images,
        if (videos.isNotEmpty) 'videos': videos,
      });
      if (mounted) Navigator.of(context).pop(updated);
      return;
    } on PublishError catch (e) {
      _error = e.message;
    } on SocketException {
      _error = 'Нет подключения к интернету';
    } on http.ClientException {
      _error = 'Нет подключения к интернету';
    } on TimeoutException {
      _error = 'Сервер не отвечает. Перед повтором проверьте ленту: '
          'новость могла уже опубликоваться.';
    } catch (_) {
      // Подробности не выводим: в них может оказаться токен.
      _error = 'Не удалось опубликовать. Проверьте токен и файл places.json.';
    }
    if (mounted) setState(() => _busy = false);
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    bool isRequired = false,
    bool link = false,
    bool secret = false,
    int lines = 1,
  }) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextFormField(
          controller: controller,
          enabled: !_busy,
          obscureText: secret,
          enableSuggestions: !secret,
          autocorrect: !secret && !link,
          minLines: lines,
          maxLines: lines == 1 ? 1 : 12,
          keyboardType: link ? TextInputType.url : null,
          decoration: InputDecoration(
            labelText: label,
            border: const OutlineInputBorder(),
          ),
          validator: (value) {
            final v = (value ?? '').trim();
            if (isRequired && v.isEmpty) return 'Заполните поле';
            if (link && v.isNotEmpty && !v.startsWith('https://')) {
              return 'Ссылка должна начинаться с https://';
            }
            return null;
          },
        ),
      );

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: const Text('Опубликовать новость')),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _field(_title, 'Заголовок', isRequired: true),
                _field(_body, 'Текст новости', isRequired: true, lines: 5),
                ..._mediaSection(),
                _field(_token, 'Токен', isRequired: true, secret: true),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(_error!,
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error)),
                  ),
                FilledButton(
                  onPressed: _busy || _picking ? null : _publish,
                  child: _busy
                      ? const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Опубликовать'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class RemoteImage extends StatelessWidget {
  const RemoteImage(this.url, {this.wide = false, super.key});
  final String url;
  final bool wide; // 16:9 по ширине вместо фиксированной высоты

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) => Image.network(
          url,
          fit: BoxFit.cover,
          height: wide ? constraints.maxWidth * 9 / 16 : 180,
          width: double.infinity,
          errorBuilder: (_, __, ___) => const SizedBox(),
        ),
      );
}

class NewsVideo extends StatefulWidget {
  const NewsVideo(this.url, {required this.active, super.key});
  final String url;
  final bool active;

  @override
  State<NewsVideo> createState() => _NewsVideoState();
}

class _NewsVideoState extends State<NewsVideo> {
  static VideoPlayerController? _playing;
  VideoPlayerController? _controller;
  bool _failed = false;
  double _placeholderHeight = 180;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init({Duration start = Duration.zero}) async {
    VideoPlayerController? controller;
    try {
      controller = VideoPlayerController.networkUrl(Uri.parse(widget.url));
      _controller = controller;
      await controller.initialize();
      if (start > Duration.zero && mounted && _controller == controller) {
        await controller.seekTo(start);
      }
    } catch (e) {
      debugPrint('Ошибка видео: $e');
      _failed = true;
    }
    if (mounted && _controller == controller) setState(() {});
  }

  void _forget() {
    if (_playing == _controller) _playing = null;
  }

  void _retry() {
    _forget();
    _controller?.dispose();
    setState(() {
      _controller = null;
      _failed = false;
    });
    _init();
  }

  // Ушли на другую вкладку — ставим на паузу.
  @override
  void didUpdateWidget(NewsVideo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active) _controller?.pause();
  }

  @override
  void dispose() {
    _forget();
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _toggle(VideoPlayerController c) async {
    if (c.value.isPlaying) {
      await c.pause();
    } else {
      if (c.value.position >= c.value.duration) await c.seekTo(Duration.zero);
      if (!mounted || !widget.active || _controller != c) return;
      final previous = _playing;
      _playing = c;
      if (previous != c) await previous?.pause();
      if (_controller == c) await c.play();
    }
  }

  Future<void> _openFullscreen(VideoPlayerController c) async {
    final position = c.value.position;
    final navigator = Navigator.of(context, rootNavigator: true);
    // Освобождаем плеер ленты; место под ним сохраняем той же высоты.
    _placeholderHeight = context.size?.height ?? 180;
    if (_playing != c) await _playing?.pause();
    _forget();
    setState(() => _controller = null);
    await c.pause();
    await c.dispose();

    final end = await navigator.push<Duration>(
      MaterialPageRoute(
        builder: (_) => FullscreenVideo(widget.url, start: position),
      ),
    );
    if (mounted) await _init(start: end ?? position);
  }

  Widget _error() => TextButton.icon(
        onPressed: _retry,
        icon: const Icon(Icons.refresh),
        label: const Text('Видео не загрузилось. Повторить'),
      );

  @override
  Widget build(BuildContext context) {
    final c = _controller;
    if (_failed) return _error();
    if (c == null) return SizedBox(height: _placeholderHeight);
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: c,
      builder: (context, value, _) {
        if (value.hasError) return _error();
        if (!value.isInitialized) {
          return const SizedBox(
            height: 180,
            child: Center(child: CircularProgressIndicator()),
          );
        }
        return Column(
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 400),
              child: AspectRatio(
                aspectRatio: value.aspectRatio,
                child: VideoPlayer(c),
              ),
            ),
            VideoProgressIndicator(c, allowScrubbing: true),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: value.isPlaying ? 'Пауза' : 'Воспроизвести',
                  icon: Icon(value.isPlaying ? Icons.pause : Icons.play_arrow),
                  onPressed: () => _toggle(c),
                ),
                IconButton(
                  tooltip: 'На весь экран',
                  icon: const Icon(Icons.fullscreen),
                  onPressed: () => _openFullscreen(c),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class FullscreenVideo extends StatefulWidget {
  const FullscreenVideo(this.url, {required this.start, super.key});
  final String url;
  final Duration start;

  @override
  State<FullscreenVideo> createState() => _FullscreenVideoState();
}

class _FullscreenVideoState extends State<FullscreenVideo> {
  late final VideoPlayerController _controller;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    _controller = VideoPlayerController.networkUrl(Uri.parse(widget.url));
    _init();
  }

  Future<void> _init() async {
    try {
      await _controller.initialize();
      if (!mounted) return;
      await _controller.seekTo(widget.start);
      if (!mounted) return;
      await _controller.play();
    } catch (e) {
      debugPrint('Ошибка видео: $e');
      _failed = true;
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _controller.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    super.dispose();
  }

  // Возвращаем в ленту позицию, на которой остановились.
  void _close() => Navigator.of(context).pop(
        _controller.value.isInitialized
            ? _controller.value.position
            : widget.start,
      );

  Future<void> _toggle() async {
    final value = _controller.value;
    if (value.isPlaying) {
      await _controller.pause();
    } else {
      if (value.position >= value.duration) {
        await _controller.seekTo(Duration.zero);
      }
      if (mounted) await _controller.play();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<Duration>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: ValueListenableBuilder<VideoPlayerValue>(
          valueListenable: _controller,
          builder: (context, value, _) => Stack(
            fit: StackFit.expand,
            children: [
              Center(
                child: _failed || value.hasError
                    ? const Text('Не удалось загрузить видео',
                        style: TextStyle(color: Colors.white))
                    : value.isInitialized
                        ? AspectRatio(
                            aspectRatio: value.aspectRatio,
                            child: VideoPlayer(_controller),
                          )
                        : const CircularProgressIndicator(),
              ),
              SafeArea(
                child: Column(
                  children: [
                    Align(
                      alignment: Alignment.topRight,
                      child: IconButton(
                        tooltip: 'Выйти из полноэкранного режима',
                        color: Colors.white,
                        icon: const Icon(Icons.fullscreen_exit),
                        onPressed: _close,
                      ),
                    ),
                    const Spacer(),
                    if (value.isInitialized) ...[
                      VideoProgressIndicator(_controller, allowScrubbing: true),
                      IconButton(
                        tooltip: value.isPlaying ? 'Пауза' : 'Воспроизвести',
                        color: Colors.white,
                        icon: Icon(
                            value.isPlaying ? Icons.pause : Icons.play_arrow),
                        onPressed: _toggle,
                      ),
                    ],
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

class NewsTab extends StatelessWidget {
  const NewsTab(this.news,
      {required this.active, required this.onOpen, super.key});
  final List<News> news;
  final bool active;
  final ValueChanged<int> onOpen;

  @override
  Widget build(BuildContext context) {
    if (news.isEmpty) return const Center(child: Text('Новостей пока нет'));
    return ListView.builder(
      padding: const EdgeInsets.all(8),
      itemCount: news.length,
      itemBuilder: (context, i) {
        final n = news[i];
        final photo = n.images.isEmpty ? null : n.images.first;
        final video = n.videos.isEmpty ? null : n.videos.first;
        final player = video == null
            ? null
            : NewsVideo(video, active: active, key: ValueKey(video));
        return Card(
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => onOpen(i),
            child: Column(
              children: [
                if (photo != null)
                  RemoteImage(photo, wide: true)
                else if (player != null)
                  player,
                ListTile(
                  title: Text(n.title),
                  subtitle: Text('${n.formattedDate}\n\n${n.body}'),
                ),
                if (photo != null && player != null) player,
              ],
            ),
          ),
        );
      },
    );
  }
}

class NewsDetailScreen extends StatefulWidget {
  const NewsDetailScreen(this.news, {required this.initialIndex, super.key});
  final List<News> news;
  final int initialIndex;

  @override
  State<NewsDetailScreen> createState() => _NewsDetailScreenState();
}

class _NewsDetailScreenState extends State<NewsDetailScreen> {
  late final _pages = PageController(initialPage: widget.initialIndex);
  late int _index = widget.initialIndex;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  void _goTo(int index) => _pages.animateToPage(
        index,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );

  // Невидимые страницы PageView уничтожаются, поэтому каждая
  // новость открывается с самого верха.
  Widget _page(BuildContext context, int i) {
    final n = widget.news[i];
    final theme = Theme.of(context);

    return SingleChildScrollView(
      key: ValueKey(i),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (n.images.isNotEmpty) Gallery(n.images),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(n.title, style: theme.textTheme.headlineSmall),
                const SizedBox(height: 8),
                Text(
                  n.formattedDate,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 16),
                Text(n.body,
                    style: theme.textTheme.bodyLarge?.copyWith(height: 1.5)),
              ],
            ),
          ),
          // Плееры есть только у текущей страницы.
          for (var j = 0; j < n.videos.length; j++)
            i == _index
                ? NewsVideo(n.videos[j],
                    active: true, key: ValueKey('$j ${n.videos[j]}'))
                : const SizedBox(height: 180),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Новость')),
      body: PageView.builder(
        controller: _pages,
        itemCount: widget.news.length,
        onPageChanged: (i) => setState(() => _index = i),
        itemBuilder: _page,
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _index > 0 ? () => _goTo(_index - 1) : null,
                  icon: const Icon(Icons.chevron_left),
                  label: const Text('Предыдущая запись',
                      textAlign: TextAlign.center),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _index < widget.news.length - 1
                      ? () => _goTo(_index + 1)
                      : null,
                  icon: const Icon(Icons.chevron_right),
                  iconAlignment: IconAlignment.end,
                  label: const Text('Следующая запись',
                      textAlign: TextAlign.center),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Widget brokenPhoto() => const Center(
      child: Icon(Icons.broken_image, size: 48, color: Colors.grey),
    );

/// Галерея в новости: листается сама и не переключает новости.
class Gallery extends StatefulWidget {
  const Gallery(this.urls, {super.key});
  final List<String> urls;

  @override
  State<Gallery> createState() => _GalleryState();
}

class _GalleryState extends State<Gallery> {
  final _pages = PageController();
  int _index = 0;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return Column(
      children: [
        SizedBox(
          height: math.min(size.width, size.height * 0.7),
          child: PageView.builder(
            controller: _pages,
            // Забирает свайп, даже если фото одно.
            physics: const AlwaysScrollableScrollPhysics(
                parent: ClampingScrollPhysics()),
            itemCount: widget.urls.length,
            onPageChanged: (i) => setState(() => _index = i),
            itemBuilder: (context, i) => GestureDetector(
              onTap: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => PhotoViewer(widget.urls, initialIndex: i),
                ),
              ),
              child: Image.network(
                widget.urls[i],
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => brokenPhoto(),
              ),
            ),
          ),
        ),
        if (widget.urls.length > 1)
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < widget.urls.length; i++)
                Container(
                  width: 8,
                  height: 8,
                  margin: const EdgeInsets.fromLTRB(3, 8, 3, 0),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: i == _index
                        ? Theme.of(context).colorScheme.primary
                        : Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

/// Фото на весь экран с перелистыванием и масштабированием.
class PhotoViewer extends StatefulWidget {
  const PhotoViewer(this.urls, {required this.initialIndex, super.key});
  final List<String> urls;
  final int initialIndex;

  @override
  State<PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<PhotoViewer> {
  late final _pages = PageController(initialPage: widget.initialIndex);
  bool _zoomed = false;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          PageView.builder(
            controller: _pages,
            // При увеличении палец двигает фото, а не листает.
            physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
            itemCount: widget.urls.length,
            onPageChanged: (_) => setState(() => _zoomed = false),
            itemBuilder: (_, i) => ZoomablePhoto(
              widget.urls[i],
              onZoom: (zoomed) {
                if (zoomed != _zoomed) setState(() => _zoomed = zoomed);
              },
            ),
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.topRight,
              child: IconButton.filledTonal(
                tooltip: 'Закрыть',
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class ZoomablePhoto extends StatefulWidget {
  const ZoomablePhoto(this.url, {required this.onZoom, super.key});
  final String url;
  final ValueChanged<bool> onZoom;

  @override
  State<ZoomablePhoto> createState() => _ZoomablePhotoState();
}

class _ZoomablePhotoState extends State<ZoomablePhoto> {
  final _transform = TransformationController();
  Offset _tap = Offset.zero;

  @override
  void initState() {
    super.initState();
    _transform.addListener(() =>
        widget.onZoom(_transform.value.getMaxScaleOnAxis() > 1.01));
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _doubleTap() {
    const scale = 2.5;
    _transform.value = _transform.value.getMaxScaleOnAxis() <= 1.01
        ? (Matrix4.identity()
          ..translate(-_tap.dx * (scale - 1), -_tap.dy * (scale - 1))
          ..scale(scale))
        : Matrix4.identity();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
        onDoubleTapDown: (details) => _tap = details.localPosition,
        onDoubleTap: _doubleTap,
        child: InteractiveViewer(
          transformationController: _transform,
          minScale: 1,
          maxScale: 5,
          child: Image.network(
            widget.url,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => brokenPhoto(),
          ),
        ),
      );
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
          urlTemplate:
              'https://core-renderer-tiles.maps.yandex.net/tiles?l=map&x={x}&y={y}&z={z}&scale=1&lang=ru_RU&projection=web_mercator',
          userAgentPackageName: 'ru.chevau.chevau',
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
          source: const Text('© Яндекс'),
          onTap: () => _open(Uri.parse('https://yandex.ru/maps')),
        ),
      ],
    );
  }
}

class AboutTab extends StatelessWidget {
  const AboutTab({this.imageUrl, super.key});
  final String? imageUrl;

  @override
  Widget build(BuildContext context) {
    final image = imageUrl;
    return SingleChildScrollView(
      child: Column(
        children: [
          if (image != null && image.isNotEmpty) RemoteImage(image),
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text(
              'Здесь будет рассказ о городе: история, достопримечательности '
              'и полезная информация для жителей и гостей.',
              style: TextStyle(fontSize: 16, height: 1.5),
            ),
          ),
        ],
      ),
    );
  }
}
