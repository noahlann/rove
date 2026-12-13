import 'dart:typed_data';

class Attachment {
  const Attachment(this.name, this.bytes, this.mime);
  final String name, mime;
  final Uint8List bytes;
  bool get image =>
      [
        'image/png',
        'image/jpeg',
        'image/jpg',
        'image/gif',
        'image/webp',
      ].contains(mime) ||
      RegExp(r'\.(png|jpe?g|gif|webp)$', caseSensitive: false).hasMatch(name);
}
