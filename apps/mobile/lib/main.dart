import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSize = 64;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 32 * 1024 * 1024;
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'Droid Sans Fallback',
    ], await rootBundle.loadString('assets/fonts/LICENSE'));
    yield LicenseEntryWithLineBreaks(const [
      'DejaVu fonts',
    ], await rootBundle.loadString('assets/fonts/DEJAVU-LICENSE'));
    yield LicenseEntryWithLineBreaks(const [
      'Roboto',
    ], await rootBundle.loadString('assets/fonts/ROBOTO-LICENSE'));
    yield LicenseEntryWithLineBreaks(const [
      'Noto fallback fonts',
    ], await rootBundle.loadString('assets/fonts/NOTO-LICENSE'));
  });
  runApp(const RoveApp());
}
