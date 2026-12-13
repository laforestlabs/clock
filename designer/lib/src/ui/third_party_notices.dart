import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show AssetBundle, Clipboard, ClipboardData;

/// Notices for the app and its bundled firmware, not the version on a paired
/// mirror. The index and every document come from the same local asset bundle.
class ThirdPartyNotices extends StatefulWidget {
  const ThirdPartyNotices({super.key});

  @override
  State<ThirdPartyNotices> createState() => _ThirdPartyNoticesState();
}

typedef _Document = ({String title, String file, String sha256});
typedef _Notice = ({
  String id,
  String title,
  String version,
  String summary,
  List<_Document> documents,
});
typedef _Catalogue = ({String version, List<_Notice> own, List<_Notice> shared});

Future<_Catalogue> _loadCatalogue(AssetBundle bundle, String target) async {
  final source = await bundle.loadString('assets/notices/$target/index.json');
  final index = jsonDecode(source) as Map<String, dynamic>;
  if (index['schema'] != 1 || index['target'] != target) {
    throw const FormatException('Unexpected notice catalogue');
  }
  final own = <_Notice>[];
  final shared = <_Notice>[];
  for (final entry in index['entries'] as List<dynamic>) {
    final section = switch (entry['scope']) {
      'shared' => shared,
      final scope when scope == target => own,
      _ => throw const FormatException('Unexpected notice scope'),
    };
    final documents = <_Document>[];
    for (final document in entry['documents'] as List<dynamic>) {
      final file = document['file'] as String;
      if (file.isEmpty || file == '.' || file == '..' ||
          file.contains('/') || file.contains('\\')) {
        throw const FormatException('Expected a document in this catalogue');
      }
      documents.add((title: document['title'] as String, file: file,
          sha256: document['sha256'] as String));
    }
    section.add((
      id: entry['id'] as String,
      title: entry['title'] as String,
      version: entry['version'] as String,
      summary: entry['summary'] as String,
      documents: documents,
    ));
  }
  return (version: index['version'] as String, own: own, shared: shared);
}

class _ThirdPartyNoticesState extends State<ThirdPartyNotices> {
  // First used in build, when DefaultAssetBundle is available. Rebuilding or
  // backing out of a document doesn't reload either catalogue.
  late final _bundle = DefaultAssetBundle.of(context);
  late final _android = _loadCatalogue(_bundle, 'android');
  late final _firmware = _loadCatalogue(_bundle, 'firmware');

  Widget _group(String title, String subtitle, String target, List<_Notice> entries) {
    return ListTile(
      title: Text(title),
      subtitle: subtitle.isEmpty ? null : Text(subtitle),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => _ComponentList(title: title, entries: entries,
            bundle: _bundle, target: target),
      )),
    );
  }

  Widget _catalogue(String target, String label, Future<_Catalogue> future) {
    return FutureBuilder<_Catalogue>(future: future, builder: (context, snapshot) {
      if (snapshot.hasError) {
        return _Message('The ${target == 'firmware' ? 'mirror firmware and shared' : 'Android app'} '
            'notice catalogue could not be read from this app.');
      }
      final catalogue = snapshot.data;
      if (catalogue == null) return LinearProgressIndicator(semanticsLabel: 'Loading $label notices');
      return Column(children: [
        if (catalogue.shared.isNotEmpty)
          _group('Shared by app and mirror', '', target, catalogue.shared),
        _group(label, catalogue.version.isEmpty ? '' : 'Bundled release ${catalogue.version}',
            target, catalogue.own),
      ]);
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Third-party notices')),
    body: SafeArea(child: SingleChildScrollView(child: Column(children: [
      _catalogue('android', 'Android app', _android),
      _catalogue('firmware', 'Mirror firmware', _firmware),
      const Divider(),
      ListTile(
        title: const Text('Flutter and package licences'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => showLicensePage(context: context, applicationName: 'Mirror Designer'),
      ),
    ]))),
  );
}

class _Message extends StatelessWidget {
  const _Message(this.message);
  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(16),
    child: Semantics(liveRegion: true, child: Text(message)),
  );
}

class _ComponentList extends StatelessWidget {
  const _ComponentList({required this.title, required this.entries,
    required this.bundle, required this.target});
  final String title;
  final List<_Notice> entries;
  final AssetBundle bundle;
  final String target;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(title)),
    body: SafeArea(child: entries.isEmpty
        ? const _Message('No components are listed in this catalogue.')
        : ListView.builder(
            itemCount: entries.length,
            itemBuilder: (context, index) {
              final entry = entries[index];
              return ExpansionTile(
                key: PageStorageKey(entry.id),
                title: Text(entry.title),
                subtitle: entry.version.isEmpty ? null : Text('Version ${entry.version}'),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                    child: SelectionArea(child: Text(entry.summary)),
                  ),
                  if (entry.documents.isEmpty)
                    const _Message('No documents are listed for this component.'),
                  for (final document in entry.documents)
                    ListTile(
                      title: Text(document.title),
                      leading: const Icon(Icons.description_outlined),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (_) => _DocumentPage(document: document,
                            component: entry.title, bundle: bundle, target: target),
                      )),
                    ),
                ],
              );
            },
          )),
  );
}

typedef _Contents = ({String text, List<int> starts});

_Contents _decodeDocument(({Uint8List bytes, String hash}) input) {
  if (input.bytes.isEmpty || sha256.convert(input.bytes).toString() != input.hash) {
    throw const FormatException('The notice does not match its catalogue');
  }
  String text;
  try {
    text = utf8.decode(input.bytes);
  } on FormatException {
    // Some upstream copyrights use Latin-1. Do not replace their accented
    // names, or transcode the original bytes stored with the release.
    text = latin1.decode(input.bytes);
  }
  // Keep the CA collection scrollable without laying out thousands of lines
  // in a single paragraph. Break only at real line endings.
  final starts = <int>[0];
  while (starts.last + 4096 < text.length) {
    final newline = text.indexOf('\n', starts.last + 4096);
    if (newline < 0) break;
    starts.add(newline + 1);
  }
  return (text: text, starts: starts);
}

class _DocumentPage extends StatefulWidget {
  const _DocumentPage({required this.document, required this.component,
    required this.bundle, required this.target});
  final _Document document;
  final String component;
  final AssetBundle bundle;
  final String target;

  @override
  State<_DocumentPage> createState() => _DocumentPageState();
}

class _DocumentPageState extends State<_DocumentPage> {
  late final _contents = _load();

  Future<_Contents> _load() async {
    final document = widget.document;
    final data = await widget.bundle.load('assets/notices/${widget.target}/${document.file}');
    final input = (bytes: Uint8List.sublistView(data), hash: document.sha256);
    // Like AssetBundle.loadString, keep a large document off the UI isolate.
    if (data.lengthInBytes > 50 * 1024) return compute(_decodeDocument, input);
    return _decodeDocument(input);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<_Contents>(
    future: _contents,
    builder: (context, snapshot) {
      final contents = snapshot.data;
      return Scaffold(
        appBar: AppBar(title: const Text('Notice document'), actions: [
          if (contents != null)
            IconButton(tooltip: 'Copy document', icon: const Icon(Icons.copy),
                onPressed: () => Clipboard.setData(ClipboardData(text: contents.text))),
        ]),
        body: SafeArea(child: snapshot.hasError
            ? _Message('“${widget.document.title}” for ${widget.component} could not be read '
                'or verified against the bundled catalogue.')
            : contents == null
                ? const Center(child: CircularProgressIndicator(semanticsLabel: 'Loading document'))
                : _reader(context, contents)),
      );
    },
  );

  Widget _reader(BuildContext context, _Contents contents) {
    final style = Theme.of(context).textTheme.bodyMedium;
    return SelectionArea(child: Scrollbar(child: ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: contents.starts.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(padding: const EdgeInsets.only(bottom: 16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Semantics(header: true, child: Text(widget.document.title,
                  style: Theme.of(context).textTheme.titleLarge)),
              Text('${widget.component} · ${widget.document.file}'),
            ]),
          );
        }
        final end = index == contents.starts.length ? contents.text.length : contents.starts[index] - 1;
        return Text(contents.text.substring(contents.starts[index - 1], end),
            style: widget.document.file.endsWith('.pem') ? style?.copyWith(fontFamily: 'monospace') : style);
      },
    )));
  }
}
