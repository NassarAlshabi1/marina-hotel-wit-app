// ✅ Tag: integration — يُستثنى عبر --exclude-tags integration في CI
@Tags(['integration'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/cloudflare_sdk_compat.dart';
import 'package:marina_hotel_mobile/services/cloudflare_app_config.dart';

const String devKey = String.fromEnvironment(
  'CLOUDFLARE_DEV_KEY',
  defaultValue: '',
);

void main() {
  final bool hasDevKey = devKey.isNotEmpty;
  const String skipReason =
      'APPWRITE_DEV_KEY not provided; skipping integration test.';

  test(
    'Appwrite integration: listDocuments with devKey',
    () async {
      final client = CloudflareClient()
        ..setEndpoint(CloudflareAppConfig.endpoint)
        ..setProject(CloudflareAppConfig.projectId);

      if (hasDevKey) {
        client.setDevKey(devKey);
      }

      final db = CloudflareDatabases(client);

      // نفس مسار الإنتاج (appwrite_service.listDocuments)؛ هجرة الاختبار
      // إلى TablesDB.listRows تفصلها عن الكود الذي يغطيه.
      // ignore: deprecated_member_use
      final res = await db.listDocuments(
        databaseId: CloudflareAppConfig.databaseId,
        collectionId: CloudflareAppConfig.roomsCollectionId,
        queries: ['limit(1)'],
      );

      // Just ensure we got a valid response structure
      expect(res.documents, isA<List<CloudflareDocument>>());
    },
    skip: hasDevKey ? false : skipReason,
  );
}
