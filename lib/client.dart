/// Public runtime surface for generated Spry clients.
library;

/// HTTP types used by generated clients.
export 'package:ht/ht.dart' show BodyInit, HttpMethod;
export 'package:oxy/oxy.dart'
    show
        Client,
        ClientOptions,
        Headers,
        Request,
        Response,
        StatusError,
        URLSearchParams;

/// Base runtime types for generated Spry clients.
export 'src/client/base_client.dart';

/// Shared base type for generated route helpers.
export 'src/client/client_routes.dart';
