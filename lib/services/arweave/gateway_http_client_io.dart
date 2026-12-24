import 'package:http/http.dart';

/// See `gateway_http_client.dart`.
Client gatewayHttpClient() => Client();

/// A client for reading a witness gateway: redirects are not followed when
/// the request says so (`followRedirects = false`), so a redirect is a plain
/// 3xx answer. See `PublicationRepository`.
Client witnessHttpClient() => Client();
