import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';
import 'package:web/web.dart' as web;
import 'attachment.dart';
export 'attachment.dart';

void Function() watchAttachmentInput({
  required bool Function() active,
  required void Function(List<Attachment>) onFiles,
  required void Function(Object) onError,
}) {
  Future<void> deliver(web.FileList files) async {
    try {
      if (files.length > 4) throw StateError('最多4个附件');
      final selected = List.generate(
        files.length,
        (index) => files.item(index)!,
      );
      final values = <Attachment>[];
      for (final file in selected) {
        if (file.size > 10485760) throw StateError('每个附件最多10 MiB');
        final buffer = await file.arrayBuffer().toDart;
        values.add(
          Attachment(file.name, Uint8List.view(buffer.toDart), file.type),
        );
      }
      if (active()) onFiles(values);
    } catch (error) {
      onError(error);
    }
  }

  final paste = ((web.Event event) {
    final files = (event as web.ClipboardEvent).clipboardData?.files;
    if (active() && files != null && files.length > 0) {
      event.preventDefault();
      deliver(files);
    }
  }).toJS;
  final drop = ((web.Event event) {
    final files = (event as web.DragEvent).dataTransfer?.files;
    if (active() && files != null && files.length > 0) {
      event.preventDefault();
      deliver(files);
    }
  }).toJS;
  final over = ((web.Event event) {
    if (active()) event.preventDefault();
  }).toJS;
  web.document.addEventListener('paste', paste);
  web.document.addEventListener('drop', drop);
  web.document.addEventListener('dragover', over);
  return () {
    web.document.removeEventListener('paste', paste);
    web.document.removeEventListener('drop', drop);
    web.document.removeEventListener('dragover', over);
  };
}

Future<List<Attachment>> pickAttachments({
  bool photosOnly = false,
  int limit = 4,
}) async {
  final input = web.HTMLInputElement()
    ..type = 'file'
    ..accept = photosOnly ? 'image/png,image/jpeg,image/webp,image/gif' : ''
    ..multiple = limit > 1;
  final result = Completer<List<Attachment>>();
  input.addEventListener(
    'cancel',
    ((web.Event event) {
      if (!result.isCompleted) result.complete([]);
    }).toJS,
  );
  input.addEventListener(
    'change',
    ((web.Event event) {
      () async {
        try {
          final files = input.files;
          if (files == null) {
            result.complete([]);
            return;
          }
          if (files.length > limit) throw StateError('还可选择 $limit 个附件');
          final values = <Attachment>[];
          for (var index = 0; index < files.length; index++) {
            final file = files.item(index)!;
            if (file.size > 10485760) throw StateError('每个附件最多10 MiB');
            final buffer = await file.arrayBuffer().toDart;
            values.add(
              Attachment(file.name, Uint8List.view(buffer.toDart), file.type),
            );
          }
          result.complete(values);
        } catch (error, stack) {
          result.completeError(error, stack);
        }
      }();
    }).toJS,
  );
  input.click();
  return result.future;
}

Future<void> saveDownload(Uint8List bytes, String name) async {
  final blob = web.Blob([bytes.toJS].toJS),
      url = web.URL.createObjectURL(blob),
      link = web.HTMLAnchorElement()
        ..href = url
        ..download = name;
  link.click();
  Timer(const Duration(seconds: 5), () => web.URL.revokeObjectURL(url));
}
