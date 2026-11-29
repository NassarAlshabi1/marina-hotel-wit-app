// ignore_for_file: lines_longer_than_80_chars
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/cloudflare_sdk_compat.dart';
import 'package:marina_hotel_mobile/services/secondary_cloudflare_service.dart';

/// اختبارات وحدوية لمصنّفات أخطاء upsert/delete في SecondaryCloudflareService
/// ولتطبيع المعرّف البديل (بدون شرطات).
///
/// هذه الدوالّ هي قلب المسار الظاهر في سجلات الإنتاج:
///   update → 404 (isNotFound) → altId → create
///   update → 409 (isAlreadyExists) → update
///   update → 429 (isRateLimit) → انتظار ثم create
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('isNotFoundError', () {
    test('code 404 → true', () {
      expect(
        SecondaryCloudflareService.isNotFoundError(
          CloudflareException('x', 404),
        ),
        isTrue,
      );
    });

    test('type document_not_found → true', () {
      expect(
        SecondaryCloudflareService.isNotFoundError(
          CloudflareException('missing', 400, 'document_not_found'),
        ),
        isTrue,
      );
    });

    test('رسالة تحتوي document_not_found → true', () {
      // كما في السجل: "Document with the requested ID ... could not be found."
      expect(
        SecondaryCloudflareService.isNotFoundError(
          CloudflareException(
            "document_not_found: Document with the requested ID 'abc' could not be found.",
          ),
        ),
        isTrue,
      );
    });

    test('409 ليس not-found → false', () {
      expect(
        SecondaryCloudflareService.isNotFoundError(
          CloudflareException('exists', 409),
        ),
        isFalse,
      );
    });

    test('429 ليس not-found → false', () {
      expect(
        SecondaryCloudflareService.isNotFoundError(
          CloudflareException('rate', 429),
        ),
        isFalse,
      );
    });
  });

  group('isAlreadyExistsError', () {
    test('code 409 → true', () {
      expect(
        SecondaryCloudflareService.isAlreadyExistsError(
          CloudflareException('x', 409),
        ),
        isTrue,
      );
    });

    test('type document_already_exists → true', () {
      expect(
        SecondaryCloudflareService.isAlreadyExistsError(
          CloudflareException('dup', 400, 'document_already_exists'),
        ),
        isTrue,
      );
    });

    test('type conflict → true', () {
      expect(
        SecondaryCloudflareService.isAlreadyExistsError(
          CloudflareException('c', 400, 'conflict'),
        ),
        isTrue,
      );
    });

    test('404 ليس already-exists → false', () {
      expect(
        SecondaryCloudflareService.isAlreadyExistsError(
          CloudflareException('missing', 404),
        ),
        isFalse,
      );
    });
  });

  group('isRateLimitError', () {
    test('code 429 → true', () {
      expect(
        SecondaryCloudflareService.isRateLimitError(
          CloudflareException('too many', 429),
        ),
        isTrue,
      );
    });

    test('type rate_limit → true', () {
      expect(
        SecondaryCloudflareService.isRateLimitError(
          CloudflareException('x', 400, 'rate_limit'),
        ),
        isTrue,
      );
    });

    test('type general_rate_limit_exceeded → true', () {
      expect(
        SecondaryCloudflareService.isRateLimitError(
          CloudflareException('x', 400, 'general_rate_limit_exceeded'),
        ),
        isTrue,
      );
    });

    test('404 ليس rate-limit → false', () {
      expect(
        SecondaryCloudflareService.isRateLimitError(
          CloudflareException('missing', 404),
        ),
        isFalse,
      );
    });
  });

  group('المصنّفات متعارضة صحيحاً (لا تتداخل خطأً)', () {
    test('404 حصراً not-found (ليس exists/rate)', () {
      final e = CloudflareException('missing', 404, 'document_not_found');
      expect(SecondaryCloudflareService.isNotFoundError(e), isTrue);
      expect(SecondaryCloudflareService.isAlreadyExistsError(e), isFalse);
      expect(SecondaryCloudflareService.isRateLimitError(e), isFalse);
    });

    test('429 حصراً rate-limit (ليس not-found/exists)', () {
      final e = CloudflareException('too many', 429);
      expect(SecondaryCloudflareService.isRateLimitError(e), isTrue);
      expect(SecondaryCloudflareService.isNotFoundError(e), isFalse);
      expect(SecondaryCloudflareService.isAlreadyExistsError(e), isFalse);
    });

    test('409 حصراً exists (ليس not-found/rate)', () {
      final e = CloudflareException('dup', 409, 'document_already_exists');
      expect(SecondaryCloudflareService.isAlreadyExistsError(e), isTrue);
      expect(SecondaryCloudflareService.isNotFoundError(e), isFalse);
      expect(SecondaryCloudflareService.isRateLimitError(e), isFalse);
    });
  });

  group('altDocumentId (تطبيع المعرّف بدون شرطات)', () {
    test('UUID بشرطات → يُزيلها', () {
      expect(
        SecondaryCloudflareService.altDocumentId(
          'a3069099-8e9c-4291-991e-6aeb60730d17',
        ),
        'a30690998e9c4291991e6aeb60730d17',
      );
    });

    test('معرّف بلا شرطات → سلسلة فارغة (لا بديل)', () {
      expect(
        SecondaryCloudflareService.altDocumentId(
          'a30690998e9c4291991e6aeb60730d17',
        ),
        '',
      );
    });

    test('سلسلة فارغة → فارغة', () {
      expect(SecondaryCloudflareService.altDocumentId(''), '');
    });

    test('يُزيل كل الشرطات لا الأولى فقط', () {
      expect(SecondaryCloudflareService.altDocumentId('x-y-z'), 'xyz');
    });
  });

  group('canonicalDocumentId (سياسة: المستند دائماً بشرطات)', () {
    test('صيغة قديمة بدون شرطات (32 حرف) → تُحوّل إلى شرطات', () {
      expect(
        SecondaryCloudflareService.canonicalDocumentId(
          'a30690998e9c4291991e6aeb60730d17',
        ),
        'a3069099-8e9c-4291-991e-6aeb60730d17',
      );
    });

    test('معرّف بشرطات بالفعل → يبقى كما هو', () {
      const id = 'a3069099-8e9c-4291-991e-6aeb60730d17';
      expect(SecondaryCloudflareService.canonicalDocumentId(id), id);
    });

    test('معرّف غير-UUID (whatsapp_settings) → يبقى كما هو', () {
      expect(
        SecondaryCloudflareService.canonicalDocumentId('whatsapp_settings'),
        'whatsapp_settings',
      );
    });

    test('مسافات بيضاء تُقتطع', () {
      expect(
        SecondaryCloudflareService.canonicalDocumentId(
          '  a3069099-8e9c-4291-991e-6aeb60730d17  ',
        ),
        'a3069099-8e9c-4291-991e-6aeb60730d17',
      );
    });

    test('طول غير 32 وبدون شرطات → يبقى كما هو (ليس UUID)', () {
      expect(
        SecondaryCloudflareService.canonicalDocumentId('short_id'),
        'short_id',
      );
    });

    test('canonical ثم alt: يعودان لنفس زوج الصيغتين (ذهاب وإياب)', () {
      const dashless = 'a30690998e9c4291991e6aeb60730d17';
      final canonical = SecondaryCloudflareService.canonicalDocumentId(
        dashless,
      );
      expect(canonical.contains('-'), isTrue);
      // الصيغة البديلة للمعرّف القانوني تعود إلى الصيغة القديمة بدون شرطات.
      expect(SecondaryCloudflareService.altDocumentId(canonical), dashless);
    });
  });
}
