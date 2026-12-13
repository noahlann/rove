import 'package:flutter/services.dart';
import 'attachment.dart';
export 'attachment.dart';

const _platform = MethodChannel('com.lan.rove/platform');
void Function() watchAttachmentInput({
  required bool Function() active,
  required void Function(List<Attachment>) onFiles,
  required void Function(Object) onError,
}) => () {};
Future<List<Attachment>> pickAttachments({
  bool photosOnly = false,
  int limit = 4,
}) async {
  final files =
      await _platform.invokeListMethod<dynamic>('pickAttachments', {
        'photosOnly': photosOnly,
        'limit': limit,
      }) ??
      [];
  return files.map((dynamic item) {
    final file = Map<String, dynamic>.from(item as Map);
    return Attachment(
      file['name'] as String,
      file['bytes'] as Uint8List,
      file['mime'] as String,
    );
  }).toList();
}

Future<void> saveDownload(Uint8List bytes, String name) async => _platform
    .invokeMethod<void>('saveDownload', {'name': name, 'bytes': bytes});
