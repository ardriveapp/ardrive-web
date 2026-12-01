import 'dart:convert';

import 'package:ardrive/entities/file_entity.dart';
import 'package:arweave/arweave.dart';

Map<String, dynamic>? parseCustomJsonMetadata(String? customJsonMetadata) {
  if (customJsonMetadata == null) {
    return null;
  }
  return jsonDecode(customJsonMetadata);
}

List<Tag>? parseCustomGqlTags(String? customGQLTags) {
  if (customGQLTags == null) {
    return null;
  }
  return (jsonDecode(customGQLTags) as List<dynamic>)
      .map((jsonTag) => Tag.fromJson(jsonTag))
      .toList();
}

/// The file's `dataContentEncoding` metadata field (`gzip` for a file stored
/// gzipped), read from its custom JSON metadata column. Null when the field is
/// absent, empty or not a string, or when the column does not parse.
///
/// Same rule as `FileEntity.dataContentEncoding`, for the callers that hold
/// the column and not the entity.
String? dataContentEncodingOf(String? customJsonMetadata) {
  if (customJsonMetadata == null) return null;

  try {
    final value = parseCustomJsonMetadata(
        customJsonMetadata)?[FileEntity.dataContentEncodingKey];

    return value is String && value.isNotEmpty ? value : null;
  } catch (_) {
    return null;
  }
}
