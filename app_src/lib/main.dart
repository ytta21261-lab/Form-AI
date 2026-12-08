import 'dart:convert';
import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_overlay_window/flutter_overlay_window.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const App());

dynamic at(dynamic l, int i) => (l is List && i < l.length) ? l[i] : null;

class Q {
  final String id, text, type;
  final List<String> options;
  final bool required;
  final int no;
  Q(this.id, this.text, this.type, this.options, this.required, this.no);
}

class ParsedForm {
  final String title, action;
  final List<Q> fields;
  final int pages;
  ParsedForm(this.title, this.action, this.fields, this.pages);
}

String? kindOf(dynamic t) {
  switch (t) {
    case 0: return 'text';
    case 1: return 'paragraph';
    case 2: return 'choice';
    case 3: return 'dropdown';
    case 4: return 'checkbox';
    case 5: return 'choice'; // skala linear
    case 7: return 'choice'; // grid (per baris)
    case 9: return 'date';
    case 10: return 'time';
  }
  return null;
}

const ua =
    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

Future<ParsedForm> fetchForm(String url) async {
  final r = await http.get(Uri.parse(url),
      headers: {'User-Agent': ua, 'Accept-Language': 'id,en;q=0.8'});
  if (r.statusCode != 200) {
    throw 'Gagal membuka form (HTTP ${r.statusCode}). Form harus publik tanpa login.';
  }
  final html = utf8.decode(r.bodyBytes, allowMalformed: true);
  final m = RegExp(r'FB_PUBLIC_LOAD_DATA_\s*=\s*(.*?);\s*</script>', dotAll: true)
      .firstMatch(html);
  if (m == null) throw 'Struktur form tidak ditemukan (form butuh login?).';
  final data = jsonDecode(m.group(1)!);
  final title = (at(at(data, 1), 8) ?? at(data, 3) ?? 'Form').toString();
  final items = at(at(data, 1), 1);
  final fields = <Q>[];
  int pages = 1;
  if (items is List) {
    for (final it in items) {
      final t = at(it, 3);
      if (t == 8) {
        pages++;
        continue;
      }
      final kind = kindOf(t);
      final entries = at(it, 4);
      if (kind == null || entries is! List) continue;
      final qTitle = (at(it, 1) ?? '').toString();
      for (final e in entries) {
        final id = at(e, 0)?.toString();
        if (id == null) continue;
        final opts = <String>[];
        final rawOpts = at(e, 1);
        if (rawOpts is List) {
          for (final o in rawOpts) {
            final label = at(o, 0);
            if (label != null && at(o, 4) != 1) opts.add(label.toString());
          }
        }
        var text = qTitle;
        if (t == 7) {
          final row = at(at(e, 3), 0);
          if (row != null) text = '$qTitle [baris: $row]';
        }
        fields.add(Q(id, text, kind, opts, at(e, 2) == 1, fields.length + 1));
      }
    }
  }
  var fid = RegExp(r'forms/d/e/([A-Za-z0-9_-]+)/(?:formResponse|viewform)')
      .firstMatch(html)
      ?.group(1);
  fid ??= RegExp(r'/d/e/([A-Za-z0-9_-]+)').firstMatch(url)?.group(1);
  if (fid == null) throw 'ID form tidak ditemukan.';
  return ParsedForm(title,
      'https://docs.google.com/forms/d/e/$fid/formResponse', fields, pages);
}

Future<Map<String, dynamic>> askGroq(
    String key, String model, String profile, ParsedForm f) async {
  final qs = f.fields
      .map((q) => {
            'no': q.no,
            'question': q.text,
            'type': q.type,
            if (q.options.isNotEmpty)
              'options': [
                for (var i = 0; i < q.options.length; i++)
                  '${String.fromCharCode(65 + i)}. ${q.options[i]}'
              ],
            'required': q.required,
          })
      .toList();
  final prompt = '''Kamu mengisi Google Form berjudul "${f.title}".
Profil pengisi (gunakan untuk data pribadi): ${profile.trim().isEmpty ? '(kosong)' : profile}

Aturan jawaban:
- choice/dropdown: HANYA satu huruf (A, B, C, ...) sesuai urutan options. Contoh: pilihan ke-4 = D, ke-2 = B. Tanpa teks lain.
- checkbox: array huruf, contoh ["A","C"].
- date: "YYYY-MM-DD". time: "HH:MM" (24 jam).
- text/paragraph: jawaban singkat, bahasa sama dengan pertanyaan.
- Jawab benar/paling masuk akal. Data pribadi yang tidak ada di profil: "" kecuali required=true (isi nilai wajar).
Keluaran: HANYA objek JSON {"<no>": jawaban, ...} untuk semua nomor, berurutan.

Pertanyaan:
${jsonEncode(qs)}''';
  Map<String, dynamic>? parsed;
  var lastErr = '';
  for (var attempt = 0; attempt < 3 && parsed == null; attempt++) {
    final r = await http.post(
      Uri.parse('https://api.groq.com/openai/v1/chat/completions'),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $key'
      },
      body: jsonEncode({
        'model': model,
        'messages': [
          {'role': 'user', 'content': prompt}
        ],
        'temperature': attempt == 0 ? 0.4 : 0.1
      }),
    );
    final body = utf8.decode(r.bodyBytes, allowMalformed: true);
    if (r.statusCode != 200) {
      lastErr = 'Groq HTTP ${r.statusCode}: $body';
      if (r.statusCode == 401 || r.statusCode == 404 || r.statusCode == 429) break;
      continue;
    }
    final j = jsonDecode(body);
    final txt = (j['choices'][0]['message']['content'] ?? '').toString();
    final i1 = txt.indexOf('{');
    final i2 = txt.lastIndexOf('}');
    if (i1 < 0 || i2 <= i1) {
      lastErr = 'AI tidak mengembalikan JSON. Coba ganti model.';
      continue;
    }
    try {
      parsed = Map<String, dynamic>.from(jsonDecode(txt.substring(i1, i2 + 1)));
    } catch (e) {
      lastErr = 'JSON dari AI rusak. Coba ganti model.';
    }
  }
  if (parsed == null) throw lastErr;
  return parsed;
}

String? matchOpt(List<String> opts, String v) {
  final s = v.trim().toLowerCase();
  for (final o in opts) {
    if (o == v) return o;
  }
  for (final o in opts) {
    if (o.trim().toLowerCase() == s) return o;
  }
  for (final o in opts) {
    final l = o.trim().toLowerCase();
    if (s.isNotEmpty && (l.contains(s) || s.contains(l))) return o;
  }
  return null;
}

String? pickOpt(List<String> opts, String v) {
  final t = v.trim();
  final m = RegExp(r'^([A-Za-z])(?:[\.\)\s:]|$)').firstMatch(t);
  if (m != null) {
    final i = m.group(1)!.toUpperCase().codeUnitAt(0) - 65;
    if (i >= 0 && i < opts.length) return opts[i];
  }
  return matchOpt(opts, t);
}

String show(MapEntry<Q, List<String>> a) {
  final o = a.key.options;
  if (o.isEmpty || !{'choice', 'dropdown', 'checkbox'}.contains(a.key.type)) {
    return a.value.join(', ');
  }
  return a.value.map((v) {
    final i = o.indexOf(v);
    return i < 0 ? v : '${String.fromCharCode(65 + i)}. $v';
  }).join(', ');
}

List<MapEntry<Q, List<String>>> resolve(ParsedForm f, Map<String, dynamic> ans) {
  final out = <MapEntry<Q, List<String>>>[];
  for (final q in f.fields) {
    final raw = ans[q.no.toString()] ?? ans[q.id];
    var vals = raw == null
        ? <String>[]
        : raw is List
            ? raw.map((e) => e.toString()).toList()
            : [raw.toString()];
    vals = vals.where((v) => v.trim().isNotEmpty).toList();
    if (q.options.isNotEmpty &&
        (q.type == 'choice' || q.type == 'dropdown' || q.type == 'checkbox')) {
      vals = vals.map((v) => pickOpt(q.options, v)).whereType<String>().toList();
      if (vals.isEmpty && q.required) vals = [q.options.first];
    }
    if (q.type != 'checkbox' && vals.length > 1) vals = [vals.first];
    if (vals.isNotEmpty) out.add(MapEntry(q, vals));
  }
  return out;
}

String buildBody(ParsedForm f, List<MapEntry<Q, List<String>>> answers) {
  final p = <MapEntry<String, String>>[];
  for (final a in answers) {
    final q = a.key;
    final v = a.value;
    if (q.type == 'date') {
      final d = v.first.split('-');
      if (d.length == 3) {
        p.add(MapEntry('entry.${q.id}_year', int.parse(d[0]).toString()));
        p.add(MapEntry('entry.${q.id}_month', int.parse(d[1]).toString()));
        p.add(MapEntry('entry.${q.id}_day', int.parse(d[2]).toString()));
      }
    } else if (q.type == 'time') {
      final t = v.first.split(':');
      if (t.length >= 2) {
        p.add(MapEntry('entry.${q.id}_hour', int.parse(t[0]).toString()));
        p.add(MapEntry('entry.${q.id}_minute', int.parse(t[1]).toString()));
      }
    } else {
      for (final x in v) {
        p.add(MapEntry('entry.${q.id}', x));
      }
    }
  }
  if (f.pages > 1) {
    p.add(MapEntry('pageHistory', List.generate(f.pages, (i) => i).join(',')));
  }
  return p
      .map((e) =>
          '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
      .join('&');
}

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext c) => MaterialApp(
        title: 'Form AI Groq',
        theme: ThemeData(colorSchemeSeed: Colors.deepPurple, useMaterial3: true),
        home: const Home(),
      );
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final apiKey = TextEditingController();
  final model = TextEditingController(text: 'llama-3.3-70b-versatile');
  final profile = TextEditingController();
  final link = TextEditingController();
  bool auto = false, busy = false, botNext = true, botSubmit = false, botRunning = false;
  String log = '';
  ParsedForm? form;
  List<MapEntry<Q, List<String>>> answers = [];

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      apiKey.text = p.getString('k') ?? '';
      model.text = p.getString('m') ?? model.text;
      profile.text = p.getString('p') ?? '';
      auto = p.getBool('a') ?? false;
      botNext = p.getBool('bn') ?? true;
      botSubmit = p.getBool('bs') ?? false;
      if (mounted) setState(() {});
    });
  }

  Future<void> _bot() async {
    if (!await botAlive()) {
      setState(() => log =
          'Aktifkan dulu: Aksesibilitas > Form Bot > ON, lalu kembali ke sini.');
      await openA11y();
      return;
    }
    await botStart(form!, answers, autoNext: botNext, autoSubmit: botSubmit);
    setState(() {
      botRunning = true;
      log = 'Bot jalan. Pindah ke browser yang sudah membuka form.';
    });
    _poll();
  }

  Future<void> _stopBot() async {
    await botStop();
    setState(() => botRunning = false);
  }

  Future<void> _poll() async {
    while (botRunning && mounted) {
      await Future.delayed(const Duration(seconds: 1));
      final s = await botStatus();
      if (!mounted) return;
      setState(() {
        log = s;
        if (botFinished(s)) botRunning = false;
      });
    }
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('k', apiKey.text.trim());
    await p.setString('m', model.text.trim());
    await p.setString('p', profile.text);
    await p.setBool('a', auto);
  }

  Future<void> _float() async {
    await _savePrefs();
    var ok = await FlutterOverlayWindow.isPermissionGranted();
    if (!ok) ok = await FlutterOverlayWindow.requestPermission() ?? false;
    if (!ok) {
      setState(() => log = 'Izinkan "Tampil di atas aplikasi lain", lalu coba lagi.');
      return;
    }
    if (await FlutterOverlayWindow.isActive()) {
      await FlutterOverlayWindow.closeOverlay();
    }
    await FlutterOverlayWindow.showOverlay(
      enableDrag: true,
      overlayTitle: 'Form AI',
      overlayContent: 'Mode mengambang aktif',
      flag: OverlayFlag.defaultFlag,
      alignment: OverlayAlignment.centerRight,
      positionGravity: PositionGravity.auto,
      height: 76,
      width: 44,
    );
    setState(() => log =
        'Tonjolan aktif di tepi layar. Salin link form di browser, lalu ketuk tonjolan.');
  }

  Future<void> _run() async {
    if (apiKey.text.trim().isEmpty || link.text.trim().isEmpty) {
      setState(() => log = 'Isi API key dan link form.');
      return;
    }
    setState(() {
      busy = true;
      log = 'Membaca form...';
      answers = [];
    });
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('k', apiKey.text.trim());
      await p.setString('m', model.text.trim());
      await p.setString('p', profile.text);
      await p.setBool('a', auto);
      final f = await fetchForm(link.text.trim());
      form = f;
      setState(() => log = '"${f.title}": ${f.fields.length} pertanyaan. Meminta jawaban AI...');
      final raw = await askGroq(apiKey.text.trim(), model.text.trim(), profile.text, f);
      answers = resolve(f, raw);
      if (auto) {
        await _submit();
      } else {
        setState(() => log = 'Cek jawaban, lalu tekan Kirim.');
      }
    } catch (e) {
      setState(() => log = 'Error: $e');
    } finally {
      setState(() => busy = false);
    }
  }

  Future<void> _submit() async {
    final f = form!;
    setState(() => busy = true);
    try {
      final r = await http.post(Uri.parse(f.action),
          headers: {
            'Content-Type': 'application/x-www-form-urlencoded',
            'User-Agent': ua
          },
          body: buildBody(f, answers));
      setState(() => log = (r.statusCode == 200 || r.statusCode == 302)
          ? 'Terkirim ✓ (${answers.length} jawaban)'
          : 'Gagal kirim (HTTP ${r.statusCode}). Mungkin ada pertanyaan wajib terlewat, upload file, atau login.');
    } catch (e) {
      setState(() => log = 'Error kirim: $e');
    } finally {
      setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Form AI Groq')),
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.all(16), children: [
          TextField(
              controller: link,
              decoration: const InputDecoration(
                  labelText: 'Link Google Form', border: OutlineInputBorder())),
          const SizedBox(height: 12),
          ExpansionTile(
            title: const Text('Pengaturan'),
            tilePadding: EdgeInsets.zero,
            children: [
              TextField(
                  controller: apiKey,
                  obscureText: true,
                  decoration: const InputDecoration(
                      labelText: 'Groq API key', border: OutlineInputBorder())),
              const SizedBox(height: 8),
              TextField(
                  controller: model,
                  decoration: const InputDecoration(
                      labelText: 'Model', border: OutlineInputBorder())),
              const SizedBox(height: 8),
              TextField(
                  controller: profile,
                  minLines: 2,
                  maxLines: 5,
                  decoration: const InputDecoration(
                      labelText: 'Profil (nama, NIM, kelas, dll.)',
                      border: OutlineInputBorder())),
              SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Kirim otomatis tanpa preview'),
                  value: auto,
                  onChanged: (v) => setState(() => auto = v)),
              SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Bot: klik "Berikutnya" otomatis'),
                  value: botNext,
                  onChanged: (v) {
                    setState(() => botNext = v);
                    SharedPreferences.getInstance().then((p) => p.setBool('bn', v));
                  }),
              SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Bot: klik "Kirim" otomatis'),
                  value: botSubmit,
                  onChanged: (v) {
                    setState(() => botSubmit = v);
                    SharedPreferences.getInstance().then((p) => p.setBool('bs', v));
                  }),
            ],
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
              onPressed: busy ? null : _run,
              icon: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.auto_awesome),
              label: const Text('Jawab dengan AI')),
          const SizedBox(height: 8),
          OutlinedButton.icon(
              onPressed: busy ? null : _float,
              icon: const Icon(Icons.bubble_chart),
              label: const Text('Mode mengambang')),
          const SizedBox(height: 8),
          OutlinedButton.icon(
              onPressed: openA11y,
              icon: const Icon(Icons.accessibility_new),
              label: const Text('Aktifkan akses Bot (Aksesibilitas)')),
          const SizedBox(height: 12),
          if (log.isNotEmpty) Text(log),
          for (final a in answers)
            Card(
                child: ListTile(
                    title: Text('${a.key.no}. ${a.key.text}'),
                    subtitle: Text(show(a)))),
          if (answers.isNotEmpty)
            FilledButton.icon(
                onPressed: busy ? null : (botRunning ? _stopBot : _bot),
                icon: const Icon(Icons.smart_toy),
                label: Text(botRunning ? 'Stop Bot' : 'Jalankan Bot (klik otomatis)')),
          if (answers.isNotEmpty && !auto) ...[
            const SizedBox(height: 8),
            OutlinedButton(
                onPressed: busy ? null : _submit, child: const Text('Kirim')),
          ],
        ]),
      ),
    );
  }
}

// ================= MODE MENGAMBANG =================
Future<Map<String, dynamic>> askAI(String k, String m, String p, ParsedForm f) =>
    askGroq(k, m, p, f);

Future<String> submitForm(
    ParsedForm f, List<MapEntry<Q, List<String>>> answers) async {
  try {
    final r = await http.post(Uri.parse(f.action),
        headers: {
          'Content-Type': 'application/x-www-form-urlencoded',
          'User-Agent': ua
        },
        body: buildBody(f, answers));
    return (r.statusCode == 200 || r.statusCode == 302)
        ? 'Terkirim ✓ (${answers.length} jawaban)'
        : 'Gagal kirim (HTTP ${r.statusCode}).';
  } catch (e) {
    return 'Error kirim: $e';
  }
}

String shortAns(MapEntry<Q, List<String>> a) {
  final o = a.key.options;
  if (o.isNotEmpty && {'choice', 'dropdown', 'checkbox'}.contains(a.key.type)) {
    return a.value.map((v) {
      final i = o.indexOf(v);
      return i < 0 ? '?' : String.fromCharCode(65 + i);
    }).join(',');
  }
  final t = a.value.join(', ');
  return t.length > 40 ? '${t.substring(0, 40)}…' : t;
}

const barGrad = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color(0xFF000000), Color(0xFF7A7A7A)]);

@pragma('vm:entry-point')
void overlayMain() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        colorSchemeSeed: Colors.grey),
    home: const OverlayPanel(),
  ));
}

class OverlayPanel extends StatefulWidget {
  const OverlayPanel({super.key});
  @override
  State<OverlayPanel> createState() => _OverlayPanelState();
}

class _OverlayPanelState extends State<OverlayPanel> {
  bool open = false, busy = false, auto = false, botNext = true, botSubmit = false, botRunning = false;
  final link = TextEditingController();
  String log = '', apiKey = '', model = '', profile = '';
  ParsedForm? form;
  List<MapEntry<Q, List<String>>> answers = [];

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    apiKey = p.getString('k') ?? '';
    model = p.getString('m') ?? '';
    profile = p.getString('p') ?? '';
    auto = p.getBool('a') ?? false;
    botNext = p.getBool('bn') ?? true;
    botSubmit = p.getBool('bs') ?? false;
  }

  Future<void> _toggle() async {
    if (!open) {
      await _load();
      setState(() => open = true);
      await FlutterOverlayWindow.updateFlag(OverlayFlag.focusPointer);
      await FlutterOverlayWindow.resizeOverlay(340, 520, false);
      _paste();
    } else {
      setState(() => open = false);
      await FlutterOverlayWindow.resizeOverlay(44, 76, true);
      await FlutterOverlayWindow.updateFlag(OverlayFlag.defaultFlag);
    }
  }

  Future<void> _paste() async {
    final d = await Clipboard.getData('text/plain');
    final t = d?.text?.trim() ?? '';
    if (t.contains('google.com/forms') || t.contains('forms.gle')) {
      setState(() => link.text = t);
    }
  }

  Future<void> _run() async {
    if (apiKey.isEmpty) {
      setState(() => log = 'Isi API key di aplikasi utama dulu.');
      return;
    }
    if (link.text.trim().isEmpty) {
      setState(() => log = 'Tempel link form dulu.');
      return;
    }
    setState(() {
      busy = true;
      log = 'Membaca form...';
      answers = [];
    });
    try {
      final f = await fetchForm(link.text.trim());
      form = f;
      setState(() => log = '${f.fields.length} pertanyaan. Menjawab...');
      final raw = await askAI(apiKey, model, profile, f);
      answers = resolve(f, raw);
      log = auto ? await submitForm(f, answers) : 'Cek jawaban, lalu Kirim.';
    } catch (e) {
      log = 'Error: $e';
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> _bot() async {
    if (!await botAlive()) {
      setState(() => log =
          'Aktifkan akses Bot dulu di aplikasi utama (tombol Aksesibilitas).');
      return;
    }
    await botStart(form!, answers, autoNext: botNext, autoSubmit: botSubmit);
    setState(() {
      botRunning = true;
      log = 'Bot jalan...';
    });
    await _toggle();
    _poll();
  }

  Future<void> _stopBot() async {
    await botStop();
    setState(() => botRunning = false);
  }

  Future<void> _poll() async {
    while (botRunning && mounted) {
      await Future.delayed(const Duration(seconds: 1));
      final s = await botStatus();
      if (!mounted) return;
      setState(() {
        log = s;
        if (botFinished(s)) botRunning = false;
      });
    }
  }

  Future<void> _send() async {
    setState(() => busy = true);
    final m = await submitForm(form!, answers);
    if (mounted) {
      setState(() {
        log = m;
        busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!open) {
      return Material(
        type: MaterialType.transparency,
        child: GestureDetector(
          onTap: _toggle,
          child: Container(
            decoration: const BoxDecoration(
              gradient: barGrad,
              borderRadius: BorderRadius.horizontal(left: Radius.circular(22)),
              boxShadow: [BoxShadow(color: Colors.black54, blurRadius: 6)],
            ),
            child: Center(
                child: Icon(botRunning ? Icons.smart_toy : Icons.auto_awesome,
                    color: Colors.white70, size: 20)),
          ),
        ),
      );
    }
    return Material(
      type: MaterialType.transparency,
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFF1B1B1B),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white24),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(children: [
          Container(
            decoration: const BoxDecoration(
                gradient: LinearGradient(
                    colors: [Color(0xFF000000), Color(0xFF7A7A7A)])),
            padding: const EdgeInsets.only(left: 12),
            child: Row(children: [
              const Icon(Icons.auto_awesome, size: 18, color: Colors.white70),
              const SizedBox(width: 8),
              const Expanded(
                  child: Text('Form AI',
                      style: TextStyle(fontWeight: FontWeight.bold))),
              IconButton(
                  icon: const Icon(Icons.remove), onPressed: _toggle),
              IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => FlutterOverlayWindow.closeOverlay()),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.all(10),
            child: Column(children: [
              TextField(
                controller: link,
                decoration: InputDecoration(
                  isDense: true,
                  labelText: 'Link Google Form',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                      icon: const Icon(Icons.content_paste), onPressed: _paste),
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                    onPressed: busy ? null : _run,
                    child: Text(busy ? 'Memproses...' : 'Jawab dengan AI')),
              ),
              if (log.isNotEmpty)
                Padding(
                    padding: const EdgeInsets.only(top: 6), child: Text(log)),
            ]),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                for (final a in answers)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Text('${a.key.no}. ${shortAns(a)}',
                        style: const TextStyle(fontSize: 15)),
                  ),
              ],
            ),
          ),
          if (answers.isNotEmpty)
            Padding(
              padding: const EdgeInsets.all(10),
              child: Row(children: [
                Expanded(
                  child: FilledButton(
                      onPressed: busy ? null : (botRunning ? _stopBot : _bot),
                      child: Text(botRunning ? 'Stop Bot' : 'Jalankan Bot')),
                ),
                if (!auto) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                        onPressed: busy ? null : _send,
                        child: const Text('Kirim')),
                  ),
                ],
              ]),
            ),
        ]),
      ),
    );
  }
}

// ================= BOT AKSESIBILITAS =================
Future<void> botStart(ParsedForm f, List<MapEntry<Q, List<String>>> answers,
    {required bool autoNext, required bool autoSubmit}) async {
  final p = await SharedPreferences.getInstance();
  final jobs = [
    for (final a in answers)
      {
        'no': a.key.no,
        'q': a.key.text,
        'type': a.key.type,
        'options': a.key.options,
        'answers': a.value,
      }
  ];
  await p.setString(
      'bot_job',
      jsonEncode(
          {'autoNext': autoNext, 'autoSubmit': autoSubmit, 'jobs': jobs}));
  await p.setString('bot_status', 'Menunggu bot...');
  await p.setString(
      'bot_cmd', 'start|${DateTime.now().millisecondsSinceEpoch}');
}

Future<void> botStop() async {
  final p = await SharedPreferences.getInstance();
  await p.setString('bot_cmd', 'stop|${DateTime.now().millisecondsSinceEpoch}');
}

Future<String> botStatus() async {
  final p = await SharedPreferences.getInstance();
  await p.reload();
  return p.getString('bot_status') ?? '';
}

Future<bool> botAlive() async {
  final p = await SharedPreferences.getInstance();
  await p.reload();
  final t = p.getInt('bot_alive') ?? 0;
  return DateTime.now().millisecondsSinceEpoch - t < 4000;
}

bool botFinished(String s) =>
    s.startsWith('Selesai') ||
    s.startsWith('Dihentikan') ||
    s.startsWith('Berhenti') ||
    s.startsWith('Error');

Future<void> openA11y() =>
    const AndroidIntent(action: 'android.settings.ACCESSIBILITY_SETTINGS')
        .launch();
