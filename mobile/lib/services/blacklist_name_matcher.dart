/// محرك مطابقة أسماء Blacklist — عقد نهائي موحّد حرفيًا مع Kotlin
/// (`BlacklistNameMatcher.kt` + `BlacklistContactNormalizer.kt` +
/// `BlacklistAckPolicy.kt`). أي تغيير هنا يجب أن ينعكس هناك حرفيًا،
/// وإلا تناقض الجهازان في التنبيه الأمني نفسه.
///
/// ## التطبيع والتقسيم
/// - حذف تشكيل/تطويل، همزات ألف←ا، ؤ←و، ئ/ى←ي، ة←ه في الصورة
///   القانونية، ترقيم←مسافة، لاتيني صغير. أرقام مشرقية (٠-٩ و۰-۹)
///   تُطوى في الهوية/الهاتف.
/// - حذف «بن»/«ابن» أينما وقعتا. لحم عبد+X وأبو+X وX+الدين
///   (عبد الله←عبدالله، نور الدين←نورالدين).
/// - نقحرة لاتينية بقاموس محدود فقط (Mohammed/Muhammad←محمد)؛
///   ما ليس في القاموس يطابق صورته اللاتينية التامة فقط، لا تقريب
///   لاتيني. سالم≠سليم وعمر≠عمرو عربيًا لا يُقرَّبان أبدًا.
/// - الأدوار: 4 أجزاء أول/ثانٍ/ثالث/لقب؛ 3 أجزاء أول/ثانٍ/لقب
///   (ثالثه لقب دورًا لكنه موضعي مقابل ثالث رباعي لنفس الفهرس)؛
///   جزآن: الثاني لقب إلا إن كان اسمًا شخصيًا معروفًا فيكون ثانيًا
///   (محمد أحمد ثانٍ، محمد القحطاني لقب)؛ 5+: الأخير لقب والوسط
///   أجزاء وسطى بدور الثالث.
/// - «ال» تُسقط من اللقب فقط ببقاء ≥3 أحرف، واستثناء إلياس/اليسع/
///   الياسين/آلاء/الله. الأول/الثاني/الثالث لا تُسقط منه (الحسن≠حسن).
///
/// ## التقريب
/// الأول والثاني تامّان بعد التطبيع فقط؛ الثالث واللقب فقط تقريب
/// بنفس الحرف الأول وطول أقصر ≥4 ومسافة ≤1 (≤2 عند طول ≥8)،
/// وقاموس أسماء معروفة يمنع تقريب أي اسمين معروفين مختلفين
/// (محمد/محمود، أحمد/محمد، حسن/حسين، عمر/عمرو، خالد/خالدة في أي موضع).
///
/// ## المطابقة والتصنيف
/// - مطابقة ثنائية قصوى تفضّل العدد ثم الموضعية ثم التام ثم الوزن؛
///   كل جزء مرة واحدة. موضعي = نفس الفهرس أو كلاهما الأخير (لقب).
///   عبر المواضع يُحسب نصفًا في العدد الفعّال (جزآن عبر المواضع
///   وحدهما = ضعيف لا تنبيه) ويُعرض موضع كل جزء في الطرفين.
/// - تصنيف بالفعّال: ≥4 مرتفع جدًا، ≥3 مرتفع، ≥2 مراجعة، ≥1 ضعيف
///   (لا تنبيه إلا بمعلومة إضافية). اكتمال الاسم: 2/2 كامل موضعي =
///   مرتفع، 2/2 معكوس = مراجعة، 3/3 كامل = مرتفع جدًا، 3 مقابل 4
///   بثالث موضعي = مرتفع.
/// - ندرة: أوزان لقب 2.0 > ثالث 1.5 > ثانٍ 1.2 > أول 1.0؛ فائق
///   الشيوع ×0.6؛ عبر المواضع ×0.7 في الوزن؛ التقريبي ×0.8
///   (للترتيب والعرض). مراجعة من جزأين فائقي الشيوع بلا أول موضعي
///   ولا لقب تنزل لضعيف. فائق الشيوع: محمد، أحمد، علي، عبدالله،
///   حسن، حسين، خالد، عمر، صالح، سالم، سعيد، يوسف، إبراهيم،
///   فاطمة، مريم، نورة، هدى. أمثلة المالك: (محمد أحمد صالح
///   القحطاني × محمد أحمد علي العريقي، أول+ثانٍ موضعيان) مراجعة
///   حرفيًا، (علي عبدالله محمد القحطاني × خالد عبدالله صالح
///   القحطاني) مراجعة، (أحمد سالم محمد العريقي × أحمد خالد محمد
///   العريقي) مرتفع.
///
/// ## هوية وهاتف وإقرار
/// - هوية مطابقة بعد التطبيع = مرتفع جدًا مستقل ولو بلا جزء اسم؛
///   هاتف مطابق = مرتفع على الأقل وحده؛ جزء+هاتف = مرتفع مفسَّر؛
///   جزآن فأكثر+هاتف يرفع درجة. تطبيع هاتف: ‎+967/00/0‎ ومسافات
///   وشرطات وأرقام ٠-٩ و۰-۹، لا يطابق إلا بطول مطبّع ≥9؛ هوية ≥4.
/// - إقرار ومنع تكرار: نفس الحجز والسجل والاسم المطبّع ومستوى لا
///   يرتفع ولا دليل هوية/هاتف جديد = لا تنبيه؛ أي تغيّر يعيده.
///   فرق تخزين موثّق: Kotlin يسجّل الإقرار في `audit_logs` المزامَن،
///   وDart محليًا في SharedPreferences (لا مكافئ مزامَن جاهز هنا) —
///   فرق تخزين لا فرق مستوى تنبيه.
/// - إخفاء هوية/هاتف/سبب عن غير المدير/المشرف كما هو.
/// - التشابه ليس إثبات هوية، ولا يمنع الحجز تلقائيًا أبدًا.
library;

enum BlacklistMatchLevel { none, weak, review, high, veryHigh }

extension BlacklistMatchLevelLabel on BlacklistMatchLevel {
  String get label => switch (this) {
    BlacklistMatchLevel.none => 'لا تطابق',
    BlacklistMatchLevel.weak => 'مؤشر ضعيف',
    BlacklistMatchLevel.review => 'تنبيه للمراجعة',
    BlacklistMatchLevel.high => 'تنبيه مرتفع',
    BlacklistMatchLevel.veryHigh => 'تنبيه مرتفع جدًا',
  };

  bool get isAlert => index >= BlacklistMatchLevel.review.index;
}

enum BlacklistNamePart { first, second, third, extraMiddle, surname }

extension BlacklistNamePartLabel on BlacklistNamePart {
  String get label => switch (this) {
    BlacklistNamePart.first => 'الاسم الأول',
    BlacklistNamePart.second => 'الاسم الثاني',
    BlacklistNamePart.third => 'الاسم الثالث',
    BlacklistNamePart.extraMiddle => 'اسم أوسط إضافي',
    BlacklistNamePart.surname => 'اللقب',
  };

  /// وزن الندرة الموحّد: لقب 2.0 > ثالث 1.5 > ثانٍ 1.2 > أول 1.0.
  double get weight => switch (this) {
    BlacklistNamePart.first => 1.0,
    BlacklistNamePart.second => 1.2,
    BlacklistNamePart.third => 1.5,
    BlacklistNamePart.extraMiddle => 1.5,
    BlacklistNamePart.surname => 2.0,
  };
}

/// مقارنة جزء واحد من اسم Blacklist بما يقابله في اسم الحجز.
class BlacklistPartComparison {
  const BlacklistPartComparison({
    required this.part,
    required this.blacklistPart,
    required this.bookingPart,
    required this.bookingPartRole,
    required this.matched,
    required this.crossPosition,
    this.fuzzy = false,
  });

  /// موضع الجزء في اسم Blacklist.
  final BlacklistNamePart part;
  final String blacklistPart;

  /// الجزء المقابل في اسم الحجز: المتطابق إن وُجد، وإلا صاحب
  /// الفهرس نفسه إن وُجد، وإلا `null`.
  final String? bookingPart;

  /// موضع [bookingPart] في اسم الحجز عند التطابق (يختلف عن [part]
  /// عند المطابقة عبر المواضع).
  final BlacklistNamePart? bookingPartRole;
  final bool matched;

  /// تطابق عبر موضعين مختلفين (مخفّض الدرجة).
  final bool crossPosition;

  /// تطابق تقريبي (مسافة تحرير) لا تام بعد التطبيع.
  final bool fuzzy;

  /// وصف موضعي صريح: «الاسم الأول في القائمة = الاسم الثاني في الحجز».
  String? get positionNote =>
      matched && crossPosition && bookingPartRole != null
      ? '${part.label} في القائمة = ${bookingPartRole!.label} في الحجز'
      : null;
}

class BlacklistMatchResult {
  const BlacklistMatchResult({
    required this.blacklistName,
    required this.bookingName,
    required this.matchedCount,
    required this.availableCount,
    required this.crossPositionCount,
    required this.score,
    required this.nameLevel,
    required this.level,
    required this.comparisons,
    required this.unmatchedBookingParts,
    required this.identityMatch,
    required this.phoneMatch,
    required this.additionalInfoMatch,
    required this.reasons,
  });

  final String blacklistName;
  final String bookingName;
  final int matchedCount;

  /// `min(عدد أجزاء الطرفين)`.
  final int availableCount;

  /// عدد التطابقات عبر المواضع (تُحسب نصفًا في العدد الفعّال).
  final int crossPositionCount;

  /// العدد الفعّال للتصنيف: الموضعي كاملًا وعبر المواضع نصفًا.
  double get effectiveCount =>
      matchedCount - crossPositionCount + 0.5 * crossPositionCount;

  /// وزن ترجيحي للترتيب والعرض (ندرة/دور/موضع/تقريب) — لا يصنع
  /// مستوى وحده.
  final double score;

  /// مستوى الاسم وحده، قبل الهوية/الهاتف.
  final BlacklistMatchLevel nameLevel;

  /// المستوى النهائي بعد الهوية/الهاتف.
  final BlacklistMatchLevel level;
  final List<BlacklistPartComparison> comparisons;

  /// أجزاء اسم الحجز التي لم تُستهلك في أي تطابق (للعرض).
  final List<({BlacklistNamePart part, String token})>
  unmatchedBookingParts;
  final bool identityMatch;
  final bool phoneMatch;

  /// معلومة إضافية مطابقة (هوية أو هاتف).
  final bool additionalInfoMatch;

  /// أسباب صريحة بصياغة Kotlin: هوية/هاتف/عبر المواضع.
  final List<String> reasons;

  List<BlacklistPartComparison> get matchedParts =>
      comparisons.where((c) => c.matched).toList();

  List<BlacklistPartComparison> get differingParts =>
      comparisons.where((c) => !c.matched).toList();

  /// تنبيه أمني فعلي: مستوى مراجعة فأعلى. المؤشر الضعيف وحده
  /// لا يُنبّه (ومع هاتف مطابق يرتفع أصلًا إلى مرتفع مفسَّر).
  bool get shouldAlert => level.isAlert;

  String summary() {
    final matched = matchedParts
        .map((c) => c.positionNote ?? c.part.label)
        .join('، ');
    final differing = differingParts.map((c) => c.part.label).join('، ');
    return 'مستوى التنبيه: ${level.label} — أجزاء متطابقة: '
        '${matched.isEmpty ? 'لا شيء' : matched} — أجزاء مختلفة: '
        '${differing.isEmpty ? 'لا شيء' : differing}'
        '${reasons.isEmpty ? '' : ' — السبب: ${reasons.join('، ')}'}'
        '. التشابه ليس إثباتًا للهوية.';
  }
}

class _NamePart {
  const _NamePart(this.raw, this.canonical, this.role, this.index);

  final String raw;
  final String canonical;
  final BlacklistNamePart role;
  final int index;
}

class _PairMatch {
  const _PairMatch(this.first, this.second, this.crossPosition, this.fuzzy);

  final _NamePart first;
  final _NamePart second;
  final bool crossPosition;
  final bool fuzzy;
}

abstract final class BlacklistNameMatcher {
  // Regex ثابتة — لا تُبنى في كل استدعاء (أداء الأجهزة الضعيفة).
  static final RegExp _tashkeel = RegExp(
    r'[\u0617-\u061A\u064B-\u0652\u0670\u0653-\u065F\u06D6-\u06ED]',
  );
  static final RegExp _hamzaForms = RegExp(r'[إأٱآ]');
  static final RegExp _nonNameChars = RegExp(r'[^\u0621-\u064Aa-zA-Z0-9 ]+');
  static final RegExp _spaces = RegExp(r' +');
  static final RegExp _nonDigit = RegExp(r'[^0-9]');
  static final RegExp _nonAlnum = RegExp(r'[^A-Z0-9]');
  static final RegExp _leadingZeros = RegExp(r'^0+');

  /// «ال» أصلية لا تُسقط حتى في اللقب (بصورتها القانونية).
  static const Set<String> _alOriginal = {
    'الياس',
    'اليسع',
    'الياسين',
    'الاء',
    'الله',
  };

  /// أسماء شخصية معروفة بصورتها القانونية: لا تقريب بين مختلفين
  /// منها أبدًا، وتحدد دور الجزء الثاني في الاسم الثنائي.
  static const Set<String> knownGivenNames = {
    'محمد',
    'محمود',
    'احمد',
    'حسن',
    'حسين',
    'عمر',
    'عمرو',
    'خالد',
    'خالده',
    'علي',
    'عبدالله',
    'سالم',
    'صالح',
    'سعيد',
    'يوسف',
    'ابراهيم',
    'اسماعيل',
    'عثمان',
    'طارق',
    'وليد',
    'نبيل',
    'كريم',
    'ماجد',
    'هاني',
    'سامي',
    'رامي',
    'فادي',
    'زياد',
    'بلال',
    'حمزه',
    'اسامه',
    'انس',
    'معاذ',
    'مصطفي',
    'عبدالرحمن',
    'عبدالعزيز',
    'عبدالكريم',
    'عبدالمجيد',
    'ابوبكر',
    'ابوعلي',
    'نورالدين',
    'صلاحالدين',
    'سيفالدين',
    'علاءالدين',
    'فاطمه',
    'مريم',
    'عايشه',
    'نوره',
    'هدي',
    'ساره',
    'ريم',
    'دينا',
    'لينا',
    'مني',
    'سلمي',
    'امل',
    'ايمان',
    'خديجه',
    'زينب',
    'رقيه',
    'حفصه',
    'اسماء',
    'الاء',
    'اسيل',
    'رنا',
    'هبه',
    'دعاء',
    'وفاء',
    'صفاء',
    'سناء',
    'هناء',
    'رجاء',
    'نجلاء',
    'شيماء',
    'علياء',
    'مها',
    'رانيا',
    'عبير',
    'غاده',
    'منال',
    'سعاد',
    'لطيفه',
    'حليمه',
    'امينه',
    'جميله',
    'كريمه',
    'سليمه',
    'رحمه',
    'نعمه',
    'بسمه',
    'وسام',
    'هيثم',
    'اشرف',
    'ايمن',
    'تامر',
    'حاتم',
    'رائد',
    'ساهر',
    'عادل',
    'فارس',
    'قاسم',
    'مازن',
    'ناصر',
    'وسيم',
    'ياسر',
    'ياسين',
    'يحيي',
    'زكريا',
    'ايوب',
    'شعيب',
    'هود',
    'صالحه',
    'امنه',
    'خوله',
    'اروي',
    'بلقيس',
  };

  /// أجزاء فائقة الشيوع بصورتها القانونية (وزن ×0.6 وقاعدة الندرة).
  static const Set<String> ultraCommon = {
    'محمد',
    'احمد',
    'علي',
    'عبدالله',
    'حسن',
    'حسين',
    'خالد',
    'عمر',
    'صالح',
    'سالم',
    'سعيد',
    'يوسف',
    'ابراهيم',
    'فاطمه',
    'مريم',
    'نوره',
    'هدي',
  };

  /// نقحرة لاتينية مقصودة ومحدودة القاموس (نسخة Kotlin حرفيًا):
  /// اللاتيني المعروف يقابل صورته العربية القانونية، وغير المعروف
  /// يبقى لاتينيًا يطابق نفسه فقط.
  static const Map<String, String> _transliteration = {
    'mohammed': 'محمد',
    'muhammad': 'محمد',
    'mohamed': 'محمد',
    'mohammad': 'محمد',
    'mohamad': 'محمد',
    'muhammed': 'محمد',
    'ahmed': 'احمد',
    'ahmad': 'احمد',
    'ali': 'علي',
    'abdullah': 'عبدالله',
    'abdulla': 'عبدالله',
    'abdallah': 'عبدالله',
    'khaled': 'خالد',
    'khalid': 'خالد',
    'salem': 'سالم',
    'salim': 'سالم',
    'saleh': 'صالح',
    'salih': 'صالح',
    'omar': 'عمر',
    'umar': 'عمر',
    'omer': 'عمر',
    'hassan': 'حسن',
    'hasan': 'حسن',
    'hussein': 'حسين',
    'hussain': 'حسين',
    'husain': 'حسين',
    'yousef': 'يوسف',
    'yusuf': 'يوسف',
    'youssef': 'يوسف',
    'ibrahim': 'ابراهيم',
    'ibraheem': 'ابراهيم',
    'ismail': 'اسماعيل',
    'ismaeel': 'اسماعيل',
    'othman': 'عثمان',
    'osman': 'عثمان',
    'uthman': 'عثمان',
    'saeed': 'سعيد',
    'mahmoud': 'محمود',
    'mahmud': 'محمود',
    'mustafa': 'مصطفي',
    'mostafa': 'مصطفي',
    'tarek': 'طارق',
    'tariq': 'طارق',
    'walid': 'وليد',
    'waleed': 'وليد',
    'karim': 'كريم',
    'kareem': 'كريم',
    'nabil': 'نبيل',
    'nabeel': 'نبيل',
    'fatima': 'فاطمه',
    'fatimah': 'فاطمه',
    'mariam': 'مريم',
    'maryam': 'مريم',
    'aisha': 'عايشه',
    'aishah': 'عايشه',
    'noura': 'نوره',
    'nora': 'نوره',
    'huda': 'هدي',
    'sara': 'ساره',
    'sarah': 'ساره',
    'maha': 'مها',
    'rania': 'رانيا',
    'alqahtani': 'قحطاني',
    'qahtani': 'قحطاني',
    'alariqi': 'عريقي',
    'ariqi': 'عريقي',
    'alhaddad': 'حداد',
    'haddad': 'حداد',
  };

  /// تحويل الأرقام المشرقية (٠-٩ و۰-۹) إلى ASCII.
  static String foldEasternDigits(String input) {
    final buffer = StringBuffer();
    for (final unit in input.codeUnits) {
      if (unit >= 0x0660 && unit <= 0x0669) {
        buffer.writeCharCode(0x30 + unit - 0x0660);
      } else if (unit >= 0x06F0 && unit <= 0x06F9) {
        buffer.writeCharCode(0x30 + unit - 0x06F0);
      } else {
        buffer.writeCharCode(unit);
      }
    }
    return buffer.toString();
  }

  /// تطبيع الاسم (نسخة `ArabicNameMatcher.normalize` حرفيًا):
  /// تشكيل/تطويل يُحذف، همزات الألف←ا، ؤ←و، ئ/ى←ي، ترقيم←مسافة،
  /// لاتيني صغير. ة←ه في الصورة القانونية لا هنا.
  static String normalize(String input) {
    var s = input.trim();
    s = s.replaceAll(_tashkeel, '');
    s = s.replaceAll('\u0640', ''); // تطويل
    s = s.replaceAll(_hamzaForms, 'ا');
    s = s.replaceAll('ؤ', 'و');
    s = s.replaceAll('ئ', 'ي');
    s = s.replaceAll('ى', 'ي');
    s = s.replaceAll(_nonNameChars, ' ');
    return s.replaceAll(_spaces, ' ').trim().toLowerCase();
  }

  /// أجزاء الاسم: حذف بن/ابن ولحم المركّبات (عبد+X، أبو+X، X+الدين).
  static List<String> tokens(String name) {
    final raw = normalize(name)
        .split(' ')
        .where((t) => t.isNotEmpty && t != 'بن' && t != 'ابن')
        .toList();
    final out = <String>[];
    var i = 0;
    while (i < raw.length) {
      final t = raw[i];
      if ((t == 'عبد' || t == 'ابو') && i + 1 < raw.length) {
        out.add(t + raw[i + 1]);
        i += 2;
      } else if (t != 'الدين' &&
          i + 1 < raw.length &&
          raw[i + 1] == 'الدين') {
        out.add('${t}الدين'); // نور الدين ← نورالدين
        i += 2;
      } else {
        out.add(t);
        i++;
      }
    }
    return out;
  }

  /// صورة قانونية بلا إسقاط «ال»: تطبيع + نقحرة + ة←ه.
  static String canonicalLoose(String token) {
    final normalized = normalize(token).replaceAll(' ', '');
    final transliterated = _transliteration[normalized] ?? normalized;
    return transliterated.replaceAll('ة', 'ه');
  }

  /// الصورة القانونية لجزء بدوره: إسقاط «ال» من اللقب فقط ببقاء
  /// ≥3 أحرف، مع استثناء ما «ال» فيه أصلية.
  static String canonicalToken(String token, {required bool isSurname}) {
    var s = canonicalLoose(token);
    if (isSurname &&
        s.startsWith('ال') &&
        s.length - 2 >= 3 &&
        !_alOriginal.contains(s)) {
      s = s.substring(2);
    }
    return s;
  }

  /// أدوار الأجزاء حسب مواضعها ومحتواها (الجزء الثاني في الاسم
  /// الثنائي لقب إلا إن كان اسمًا شخصيًا معروفًا فيكون ثانيًا).
  static List<BlacklistNamePart> rolesForTokens(List<String> tokens) => [
    for (var i = 0; i < tokens.length; i++) _roleOf(tokens, i),
  ];

  static BlacklistNamePart _roleOf(List<String> tokens, int index) {
    if (index == 0) return BlacklistNamePart.first;
    if (tokens.length == 2) {
      return knownGivenNames.contains(canonicalLoose(tokens[index]))
          ? BlacklistNamePart.second
          : BlacklistNamePart.surname;
    }
    if (index == tokens.length - 1) return BlacklistNamePart.surname;
    if (index == 1) return BlacklistNamePart.second;
    return BlacklistNamePart.third;
  }

  /// أدوار بالعدد فقط (توافق خلفي؛ الثنائي لقب افتراضيًا لأن المحتوى
  /// غير متاح). المطابقة نفسها تستخدم [rolesForTokens].
  static List<BlacklistNamePart> rolesFor(int count) {
    if (count <= 0) return const [];
    if (count == 1) return const [BlacklistNamePart.first];
    if (count == 2) {
      return const [BlacklistNamePart.first, BlacklistNamePart.surname];
    }
    return [
      BlacklistNamePart.first,
      BlacklistNamePart.second,
      for (var i = 2; i < count - 1; i++) BlacklistNamePart.third,
      BlacklistNamePart.surname,
    ];
  }

  static List<_NamePart> _nameParts(String name) {
    final parts = tokens(name);
    final roles = rolesForTokens(parts);
    return [
      for (var i = 0; i < parts.length; i++)
        _NamePart(
          parts[i],
          canonicalToken(
            parts[i],
            isSurname: roles[i] == BlacklistNamePart.surname,
          ),
          roles[i],
          i,
        ),
    ];
  }

  /// تشابه جزأين مطبّعين بموضعيهما: تام بعد التطبيع، أو تقريب
  /// محروس للثالث واللقب فقط (الأول والثاني تامّان فقط).
  static bool similarParts(
    String a,
    BlacklistNamePart roleA,
    String b,
    BlacklistNamePart roleB,
  ) {
    final ca = canonicalToken(a, isSurname: roleA == BlacklistNamePart.surname);
    final cb = canonicalToken(b, isSurname: roleB == BlacklistNamePart.surname);
    if (ca == cb) return true;
    const fuzzyRoles = {
      BlacklistNamePart.third,
      BlacklistNamePart.extraMiddle,
      BlacklistNamePart.surname,
    };
    if (!fuzzyRoles.contains(roleA) || !fuzzyRoles.contains(roleB)) {
      return false;
    }
    return _guardedFuzzy(ca, cb);
  }

  static bool _guardedFuzzy(String x, String y) {
    if (x.isEmpty || y.isEmpty || x[0] != y[0]) return false;
    // اسمان معروفان مختلفان لا يُقرَّبان أبدًا (محمد/محمود ونحوها).
    if (knownGivenNames.contains(x) && knownGivenNames.contains(y)) {
      return false;
    }
    final minLen = x.length < y.length ? x.length : y.length;
    if (minLen < 4) return false;
    final allowed = minLen >= 8 ? 2 : 1;
    return _editDistance(x, y) <= allowed;
  }

  static int _editDistance(String a, String b) {
    var prev = List<int>.generate(b.length + 1, (j) => j);
    for (var i = 1; i <= a.length; i++) {
      final cur = List<int>.filled(b.length + 1, 0);
      cur[0] = i;
      for (var j = 1; j <= b.length; j++) {
        final sub = prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1);
        final del = prev[j] + 1;
        final ins = cur[j - 1] + 1;
        cur[j] = sub < del ? (sub < ins ? sub : ins) : (del < ins ? del : ins);
      }
      prev = cur;
    }
    return prev[b.length];
  }

  /// موضعي = نفس الفهرس أو كلاهما الأخير (لقب).
  static bool _isPositional(_NamePart a, int aSize, _NamePart b, int bSize) =>
      a.index == b.index || (a.index == aSize - 1 && b.index == bSize - 1);

  /// `null` = لا تشابه؛ `false` = تام؛ `true` = تقريبي.
  static bool? _fuzzyMatch(_NamePart a, _NamePart b) {
    if (a.canonical == b.canonical) return false;
    const fuzzyRoles = {BlacklistNamePart.third, BlacklistNamePart.surname};
    if (!fuzzyRoles.contains(a.role) || !fuzzyRoles.contains(b.role)) {
      return null;
    }
    return _guardedFuzzy(a.canonical, b.canonical) ? true : null;
  }

  static double _pairScore(_PairMatch pair) {
    var weight = pair.first.role.weight > pair.second.role.weight
        ? pair.first.role.weight
        : pair.second.role.weight;
    if (ultraCommon.contains(pair.first.canonical)) weight *= 0.6;
    if (pair.crossPosition) weight *= 0.7;
    if (pair.fuzzy) weight *= 0.8;
    return weight;
  }

  /// مطابقة ثنائية قصوى ببحث شامل صغير (الأسماء ≤ أجزاء معدودة):
  /// تفضّل عددًا ثم موضعية ثم تامة ثم وزنًا، وكل جزء مرة واحدة.
  static List<_PairMatch> _maximumMatching(
    List<_NamePart> a,
    List<_NamePart> b,
  ) {
    if (a.isEmpty || b.isEmpty) return const [];
    var best = <_PairMatch>[];
    List<double> rank(List<_PairMatch> pairs) => [
      pairs.length.toDouble(),
      pairs.where((p) => !p.crossPosition).length.toDouble(),
      pairs.where((p) => !p.fuzzy).length.toDouble(),
      pairs.fold(0.0, (sum, p) => sum + _pairScore(p)),
    ];
    bool better(List<_PairMatch> candidate, List<_PairMatch> current) {
      final rc = rank(candidate);
      final ru = rank(current);
      for (var i = 0; i < rc.length; i++) {
        if (rc[i] != ru[i]) return rc[i] > ru[i];
      }
      return false;
    }

    void search(int i, Set<int> usedB, List<_PairMatch> current) {
      if (i >= a.length) {
        if (better(current, best)) best = List.of(current);
        return;
      }
      // تخطي جزء القائمة الحالي.
      search(i + 1, usedB, current);
      for (var j = 0; j < b.length; j++) {
        if (usedB.contains(j)) continue;
        final fuzzy = _fuzzyMatch(a[i], b[j]);
        if (fuzzy == null) continue;
        usedB.add(j);
        current.add(
          _PairMatch(
            a[i],
            b[j],
            !_isPositional(a[i], a.length, b[j], b.length),
            fuzzy,
          ),
        );
        search(i + 1, usedB, current);
        current.removeLast();
        usedB.remove(j);
      }
    }

    search(0, <int>{}, <_PairMatch>[]);
    return best;
  }

  static BlacklistMatchLevel _maxLevel(
    BlacklistMatchLevel a,
    BlacklistMatchLevel b,
  ) => a.index >= b.index ? a : b;

  static BlacklistMatchLevel _raise(BlacklistMatchLevel level) {
    final next = level.index + 1;
    final max = BlacklistMatchLevel.veryHigh.index;
    return BlacklistMatchLevel.values[next < max ? next : max];
  }

  static BlacklistMatchLevel _levelFor({
    required List<_PairMatch> pairs,
    required int blacklistSize,
    required int bookingSize,
    required bool identityMatch,
    required bool phoneMatch,
  }) {
    if (identityMatch) return BlacklistMatchLevel.veryHigh;
    final count = pairs.length;
    final cross = pairs.where((p) => p.crossPosition).length;
    final effective = count - cross + 0.5 * cross;
    var level = effective >= 4.0
        ? BlacklistMatchLevel.veryHigh
        : effective >= 3.0
        ? BlacklistMatchLevel.high
        : effective >= 2.0
        ? BlacklistMatchLevel.review
        : count >= 1
        ? BlacklistMatchLevel.weak
        : BlacklistMatchLevel.none;
    // ندرة: جزآن فائقا الشيوع بلا أول موضعي ولا لقب لا يصنعان مراجعة.
    if (level == BlacklistMatchLevel.review &&
        count == 2 &&
        pairs.every((p) => ultraCommon.contains(p.first.canonical)) &&
        pairs.every(
          (p) =>
              p.first.role != BlacklistNamePart.surname &&
              p.second.role != BlacklistNamePart.surname,
        ) &&
        pairs.every(
          (p) =>
              p.crossPosition ||
              (p.first.role != BlacklistNamePart.first &&
                  p.second.role != BlacklistNamePart.first),
        )) {
      level = BlacklistMatchLevel.weak;
    }
    // اكتمال الاسم: كل أجزاء الطرفين متطابقة.
    final minSize = blacklistSize < bookingSize
        ? blacklistSize
        : bookingSize;
    if (count == minSize && blacklistSize == bookingSize && minSize >= 2) {
      if (cross == 0 && minSize >= 3) {
        level = _maxLevel(level, BlacklistMatchLevel.veryHigh);
      } else if (cross == 0) {
        level = _maxLevel(level, BlacklistMatchLevel.high);
      } else if (minSize == 2) {
        level = _maxLevel(level, BlacklistMatchLevel.review);
      }
    }
    if (phoneMatch) {
      level = count >= 2
          ? _raise(level)
          : _maxLevel(level, BlacklistMatchLevel.high);
    }
    return level;
  }

  /// تطبيع رقم هوية: أرقام مشرقية، إزالة الفواصل، حروف كبيرة.
  /// `null` إن كان أقصر من أن يكون دليلًا (أقل من 4 خانات).
  static String? normalizeNationalId(String? input) {
    if (input == null || input.trim().isEmpty) return null;
    final s = foldEasternDigits(input).toUpperCase().replaceAll(_nonAlnum, '');
    return s.length >= 4 ? s : null;
  }

  /// تطبيع هاتف (نسخة `BlacklistContactNormalizer`): أرقام فقط،
  /// حذف بادئة 00 الدولية، حذف الأصفار الافتتاحية، وإلحاق بادئة
  /// اليمن 967 لرقم محلي من 9 أرقام. `null` إن كان الطول المطبّع
  /// أقل من 9 (ضجيج لا دليل).
  static String? normalizePhone(String? input) {
    if (input == null || input.trim().isEmpty) return null;
    var digits = foldEasternDigits(input).replaceAll(_nonDigit, '');
    if (digits.startsWith('00') && digits.length > 2) {
      digits = digits.substring(2);
    }
    if (digits.startsWith('967')) {
      return digits.length >= 9 ? digits : null;
    }
    digits = digits.replaceAll(_leadingZeros, '');
    if (digits.length == 9) digits = '967$digits';
    return digits.length >= 9 ? digits : null;
  }

  /// مطابقة كاملة: اسم + هوية + هاتف، كلٌّ بمستواه وسببه الصريح.
  /// [additionalInfoMatch] توافق خلفي يُعامل كهاتف/هوية مدمجة كما
  /// في Kotlin (يرفع جزءًا واحدًا إلى مرتفع مفسَّر).
  static BlacklistMatchResult match({
    required String blacklistName,
    required String bookingName,
    String? blacklistNationalId,
    String? bookingNationalId,
    String? blacklistPhone,
    String? bookingPhone,
    bool additionalInfoMatch = false,
  }) {
    final a = _nameParts(blacklistName);
    final b = _nameParts(bookingName);
    final pairs = _maximumMatching(a, b);
    final byBlacklistIndex = {for (final p in pairs) p.first.index: p};
    final usedB = pairs.map((p) => p.second.index).toSet();

    final comparisons = <BlacklistPartComparison>[
      for (final partA in a)
        if (byBlacklistIndex.containsKey(partA.index))
          BlacklistPartComparison(
            part: partA.role,
            blacklistPart: partA.raw,
            bookingPart: byBlacklistIndex[partA.index]!.second.raw,
            bookingPartRole: byBlacklistIndex[partA.index]!.second.role,
            matched: true,
            crossPosition: byBlacklistIndex[partA.index]!.crossPosition,
            fuzzy: byBlacklistIndex[partA.index]!.fuzzy,
          )
        else
          BlacklistPartComparison(
            part: partA.role,
            blacklistPart: partA.raw,
            bookingPart: partA.index < b.length
                ? b[partA.index].raw
                : null,
            bookingPartRole: null,
            matched: false,
            crossPosition: false,
          ),
    ];
    final unmatchedBooking = <({BlacklistNamePart part, String token})>[
      for (final partB in b)
        if (!usedB.contains(partB.index))
          (part: partB.role, token: partB.raw),
    ];

    final idA = normalizeNationalId(blacklistNationalId);
    final idB = normalizeNationalId(bookingNationalId);
    final identityMatch = idA != null && idA == idB;
    final phoneA = normalizePhone(blacklistPhone);
    final phoneB = normalizePhone(bookingPhone);
    final phoneMatch =
        (phoneA != null && phoneA == phoneB) || additionalInfoMatch;

    final count = pairs.length;
    final cross = pairs.where((p) => p.crossPosition).length;
    final score = pairs.fold(0.0, (sum, p) => sum + _pairScore(p));
    final nameLevel = _levelFor(
      pairs: pairs,
      blacklistSize: a.length,
      bookingSize: b.length,
      identityMatch: false,
      phoneMatch: false,
    );
    final level = _levelFor(
      pairs: pairs,
      blacklistSize: a.length,
      bookingSize: b.length,
      identityMatch: identityMatch,
      phoneMatch: phoneMatch,
    );

    final reasons = <String>[
      if (identityMatch) 'رقم هوية مطابق',
      if (phoneMatch)
        count == 1 ? 'جزء اسم واحد + هاتف مطابق' : 'هاتف مطابق',
      if (cross > 0) 'تطابق عبر المواضع (مخفَّض الدرجة)',
    ];

    return BlacklistMatchResult(
      blacklistName: blacklistName,
      bookingName: bookingName,
      matchedCount: count,
      availableCount: a.length < b.length ? a.length : b.length,
      crossPositionCount: cross,
      score: score,
      nameLevel: nameLevel,
      level: level,
      comparisons: comparisons,
      unmatchedBookingParts: unmatchedBooking,
      identityMatch: identityMatch,
      phoneMatch: phoneMatch,
      additionalInfoMatch: identityMatch || phoneMatch,
      reasons: reasons,
    );
  }

  /// مفتاح منع تكرار التنبيه: حجز واحد × سجل Blacklist واحد، بالUUID.
  static String dedupeKey(String bookingUuid, String blacklistUuid) =>
      'blacklist-alert:$bookingUuid:$blacklistUuid';

  /// بصمة ثابتة للاسم المطبّع (FNV-1a) — لكشف تغيّر الاسم في
  /// الإقرارات دون حفظ الاسم نفسه. ليست بصمة أمنية.
  static String nameFingerprint(String name) {
    final normalized = _nameParts(name).map((p) => p.canonical).join(' ');
    var hash = 0x811c9dc5;
    for (final unit in normalized.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  /// إخفاء جزئي للهوية/الهاتف عن غير المدير/المشرف: آخر 3 خانات فقط.
  static String maskSensitive(String? value, {required bool canViewFull}) {
    if (value == null || value.isEmpty) return '';
    if (canViewFull) return value;
    final trimmed = value.trim();
    if (trimmed.length <= 3) return '•••';
    return '•••${trimmed.substring(trimmed.length - 3)}';
  }

  /// سبب الإدراج محجوب كليًا عن غير المدير/المشرف.
  static String maskReason(String? value, {required bool canViewFull}) {
    if (value == null || value.isEmpty) return '';
    return canViewFull ? value : 'محجوب عن غير المدير/المشرف';
  }
}
