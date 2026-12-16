/// Media types of the Hosted Pub Repository Specification v2.
library;

import 'dart:io';

/// The media type pub sends in `Accept` and expects back for API responses.
const String pubV2MediaType = 'application/vnd.pub.v2+json';

/// [ContentType] for API responses.
final ContentType pubV2ContentType = ContentType(
  'application',
  'vnd.pub.v2+json',
  charset: 'utf-8',
);

/// [ContentType] for package archives.
final ContentType archiveContentType = ContentType(
  'application',
  'octet-stream',
);
