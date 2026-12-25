import 'dart:io';

import 'package:path/path.dart' as p;

/// أسماء واردة (منتقي ملفات، اسم نزيل/موظف، عنوان تقرير، اسم أرشيف)
/// قد تحمل `../` أو فواصل Windows فتكتب خارج مجلدها القانوني.
/// هذه الدوال تأخذ مقطعًا أخيرًا واحدًا فقط وتتحقق من الاحتواء عند
/// مصرف الكتابة نفسه، لا عند كل مستدعٍ على حدة.
const int _maxFileNameLength = 180;

const Set<String> _windowsReservedNames = {
  'CON',
  'PRN',
  'AUX',
  'NUL',
  'COM1',
  'COM2',
  'COM3',
  'COM4',
  'COM5',
  'COM6',
  'COM7',
  'COM8',
  'COM9',
  'LPT1',
  'LPT2',
  'LPT3',
  'LPT4',
  'LPT5',
  'LPT6',
  'LPT7',
  'LPT8',
  'LPT9',
};

/// ينقّي اسم ملف/مجلد واحدًا: آخر مقطع بعد `/` أو `\` فقط، بلا
/// رموز مسار/تحكم/محظورة في Windows، وبلا نقاط بادئة أو لاحقة
/// تجعله مخفيًا أو `..` أو اسم جهاز محجوزًا.
String safeFileName(String? input, {String fallback = 'file'}) {
  final raw = (input ?? '').trim();
  final lastSegment = raw.split(RegExp(r'[/\\]')).last;
  var cleaned = lastSegment
      .replaceAll(RegExp(r'[\x00-\x1F\x7F:*?"<>|]'), '_')
      .trim()
      .replaceAll(RegExp(r'^\.+'), '')
      .replaceAll(RegExp(r'[. ]+$'), '')
      .trim();
  if (cleaned.isEmpty) cleaned = fallback;

  final dot = cleaned.indexOf('.');
  final stem = dot < 0 ? cleaned : cleaned.substring(0, dot);
  if (_windowsReservedNames.contains(stem.toUpperCase())) {
    cleaned = '_$cleaned';
  }

  if (cleaned.length > _maxFileNameLength) {
    final extDot = cleaned.lastIndexOf('.');
    final extension = extDot > 0 && cleaned.length - extDot <= 16
        ? cleaned.substring(extDot)
        : '';
    cleaned =
        cleaned.substring(0, _maxFileNameLength - extension.length) + extension;
    cleaned = cleaned.replaceAll(RegExp(r'[. ]+$'), '');
    if (cleaned.isEmpty) cleaned = fallback;
  }
  return cleaned;
}

/// ملف داخل [directory] حتمًا: الاسم منقّى لمقطع واحد، والمسار
/// القانوني (بعد حل الروابط الرمزية للمجلد الموجود) أبوه هو المجلد
/// نفسه؛ أي هروب يرمي صراحة بدل الكتابة بصمت في مكان آخر.
File fileWithinDirectory(
  Directory directory,
  String? fileName, {
  String fallback = 'file',
}) {
  final safeName = safeFileName(fileName, fallback: fallback);
  final dirPath = _canonicalDirectoryPath(directory);
  final candidate = File(p.join(dirPath, safeName));
  final parent = p.normalize(candidate.absolute.parent.path);
  if (parent != dirPath ||
      FileSystemEntity.typeSync(candidate.path, followLinks: false) ==
          FileSystemEntityType.link) {
    throw StateError('اسم ملف غير آمن: $fileName');
  }
  return candidate;
}

/// نظير [fileWithinDirectory] لأسماء المجلدات الواردة (أرشيف مثلًا).
Directory directoryWithinDirectory(
  Directory directory,
  String? folderName, {
  String fallback = 'folder',
}) {
  final safeName = safeFileName(folderName, fallback: fallback);
  final dirPath = _canonicalDirectoryPath(directory);
  final candidate = Directory(p.join(dirPath, safeName));
  final parent = p.normalize(candidate.absolute.parent.path);
  if (parent != dirPath ||
      FileSystemEntity.typeSync(candidate.path, followLinks: false) ==
          FileSystemEntityType.link) {
    throw StateError('اسم مجلد غير آمن: $folderName');
  }
  return candidate;
}

String _canonicalDirectoryPath(Directory directory) {
  final absolute = directory.absolute;
  try {
    return p.normalize(absolute.resolveSymbolicLinksSync());
  } on FileSystemException {
    // مجلد لم يُنشأ بعد: التطبيع وحده يكفي لأن الاسم مقطع واحد.
    return p.normalize(absolute.path);
  }
}
