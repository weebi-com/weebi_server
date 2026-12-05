import 'dart:developer';
import 'dart:async';
import 'dart:math' show Random;
import 'dart:io';
import 'dart:convert';
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:http/http.dart' as http;

import 'package:collection/collection.dart';
import 'package:fixnum/fixnum.dart';
// ignore: unnecessary_import
import 'package:protos_weebi/utils.dart' show RegExpWeebi;
// ignore: unnecessary_import
import 'package:fence_service/mongo_dart.dart' hide Timestamp;
import 'package:fence_service/mongo_pool.dart' hide Timestamp;
import 'package:protos_weebi/encrypter.dart';
import 'package:protos_weebi/extensions.dart';

import 'package:protos_weebi/grpc.dart';
import 'package:protos_weebi/protos_weebi_io.dart';

import 'package:fence_service/fence_service.dart';
import 'package:fence_service/src/weebi_logger.dart';

class PermissionAndSillyBoolean {
  final UserPermissions userPermissions;
  final bool mustChangePassword;

  /// Top-level tags from the user document. Injected into the JWT payload by
  /// fence_service (Option B) so isServiceAccount can use the strict
  /// tags + empty firmId rule. Not part of UserPermissions proto.
  final List<String>? tags;
  PermissionAndSillyBoolean({
    required this.userPermissions,
    required this.mustChangePassword,
    this.tags,
  });
}

class FenceService extends FenceServiceBase {
  final MongoDbPoolService _poolService;
  final WeebiLogger _logger = WeebiLogger.forService('fence_service');

  //final DbCollection userCollection;
  //final DbCollection pairingCodesCollection;
  //final DbCollection boutiqueCollection;
  //final DbCollection firmCollection;

  static const String pairingCodesCollectionName = 'pairing_codes';
  static const String boutiqueCollectionName = 'boutique';
  static const String firmCollectionName = 'firm';
  static const String userCollectionName = 'user';

  /// Idle lifetime of a web BFF session in MongoDB. Must match Envoy
  /// `weebi_session_id` Max-Age (604800s). Sliding-extended on each
  /// successful [getSessionInternal].
  static const Duration webSessionTtl = Duration(days: 7);

  static const Duration accessJwtTtl = Duration(days: 1);
  static const Duration refreshJwtTtl = Duration(days: 30);
  static const Duration accessJwtRefreshSkew = Duration(hours: 1);

  bool isMock;
  UserPermissions? userPermissionIfTest;
  final FirmIdAllocator firmIds;

  FenceService(
    this._poolService, {
    this.isMock = false,
    this.userPermissionIfTest,
    FirmIdAllocator? firmIds,
  }) : firmIds = firmIds ?? FirmIdAllocator();

  void _assertIsServiceAccountOrHasFirm(
      ServiceCall? call, UserPermissions userPermissions) {
    if (isMock) return;
    if (call.isServiceAccount) return;
    if (userPermissions.firmId.isEmpty) {
      throw GrpcError.failedPrecondition(
          'Missing firmId. Please create a firm first.');
    }
  }

  /// Get version information for health check using pubspec_parse
  Map<String, String> _getVersionInfo() {
    try {
      // Get the root directory of the project
      // When running from weebi_server, find pubspec files relative to current directory
      final currentDir = Directory.current.path;

      // Try multiple possible paths to handle different deployment scenarios
      final possiblePaths = [
        '$currentDir/apps/server/pubspec.yaml',
        '/apps/server/pubspec.yaml',
        '/app/apps/server/pubspec.yaml',
      ];
      final protosPaths = [
        '$currentDir/packages/protos/protos_weebi/pubspec.yaml',
        '/packages/protos/protos_weebi/pubspec.yaml',
        '/app/packages/protos/protos_weebi/pubspec.yaml',
      ];
      final fenceServicePaths = [
        '$currentDir/packages/fence_service/pubspec.yaml',
        '/packages/fence_service/pubspec.yaml',
        '/app/packages/fence_service/pubspec.yaml',
      ];
      final fenceServiceLockPaths = [
        '$currentDir/packages/fence_service/pubspec.lock',
        '/packages/fence_service/pubspec.lock',
        '/app/packages/fence_service/pubspec.lock',
      ];

      return {
        'server': Platform.environment['SERVER_VERSION'] ??
            _getVersionFromPubspecMultiplePaths(possiblePaths),
        'protos_weebi': Platform.environment['PROTOS_VERSION'] ??
            _getVersionFromPubspecMultiplePaths(protosPaths),
        'fence_service': Platform.environment['FENCE_SERVICE_VERSION'] ??
            _getVersionFromPubspecMultiplePaths(fenceServicePaths),
        // models_weebi is a pub dependency - read from pubspec.lock
        'models_weebi': Platform.environment['MODELS_VERSION'] ??
            _getVersionFromPubspecLockMultiplePaths(
                fenceServiceLockPaths, 'models_weebi'),
      };
    } catch (e) {
      _logger.error('Error getting version info', error: e);
      return {
        'server': 'unknown',
        'protos_weebi': 'unknown',
        'fence_service': 'unknown',
        'models_weebi': 'unknown',
      };
    }
  }

  /// Try multiple paths to find pubspec.yaml
  String _getVersionFromPubspecMultiplePaths(List<String> paths) {
    for (final path in paths) {
      final version = _getVersionFromPubspec(path);
      if (version != 'unknown') {
        return version;
      }
    }
    return 'unknown';
  }

  /// Try multiple paths to find pubspec.lock
  String _getVersionFromPubspecLockMultiplePaths(
      List<String> paths, String packageName) {
    for (final path in paths) {
      final version = _getVersionFromPubspecLock(path, packageName);
      if (version != 'unknown') {
        return version;
      }
    }
    return 'unknown';
  }

  /// Read version from pubspec.yaml using pubspec_parse
  String _getVersionFromPubspec(String absolutePath) {
    try {
      final pubspecFile = File(absolutePath);
      if (!pubspecFile.existsSync()) {
        _logger.debug('Pubspec file not found', extra: {'path': absolutePath});
        return 'unknown';
      }

      final pubspecContent = pubspecFile.readAsStringSync();
      final pubspec = Pubspec.parse(pubspecContent);

      return pubspec.version?.toString() ?? 'unknown';
    } catch (e) {
      _logger.warning('Error reading version from pubspec',
          extra: {'path': absolutePath});
      _logger
          .debug('Version read error details', extra: {'error': e.toString()});
      return 'unknown';
    }
  }

  /// Read version from pubspec.lock for a dependency
  String _getVersionFromPubspecLock(String lockFilePath, String packageName) {
    try {
      final lockFile = File(lockFilePath);
      if (!lockFile.existsSync()) {
        _logger.debug('Pubspec.lock file not found',
            extra: {'path': lockFilePath});
        return 'unknown';
      }

      final content = lockFile.readAsStringSync();
      // Simple regex to find the package and its version
      final pattern =
          RegExp('$packageName:.*?version: "([^"]+)"', dotAll: true);
      final match = pattern.firstMatch(content);

      if (match != null && match.groupCount >= 1) {
        return match.group(1) ?? 'unknown';
      }

      return 'unknown';
    } catch (e) {
      _logger.warning('Error reading version from pubspec.lock', extra: {
        'path': lockFilePath,
        'packageName': packageName,
      });
      _logger
          .debug('Version read error details', extra: {'error': e.toString()});
      return 'unknown';
    }
  }

  /// Check database health
  Future<bool> _checkDatabaseHealth() async {
    try {
      return await databaseMiddleware<bool>(_poolService, (db) async {
        // Simple ping to check database connectivity
        await db.runCommand({'ping': 1});
        return true;
      });
    } catch (e) {
      _logger.error('Database health check failed', error: e);
      return false;
    }
  }

  // Will use _getVersionInfo() and _checkDatabaseHealth()

  // NOTE: HTTP handlers and email service methods have been removed
  // Email service functionality is preserved in lib/src/mail/ folder:
  // - mail_service.dart: Email sending logic
  // - password_reset_service.dart: Token management
  // - email_config.dart: Configuration
  // These can be used later for a dedicated email/auth service

  @override
  Future<PendingUserResponse> createPendingUser(
      ServiceCall? call, PendingUserRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('createPendingUser', requestData: {
      'mail': request.mail,
      'firmId': request.permissions.firmId,
    });

    final mailChecked = _checkMail(request.mail);
    final passwordEncrypted = _checkAndEncryptPassword(request.password);

    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    if (request.permissions.firmId.isEmpty) {
      throw GrpcError.invalidArgument(
          'request.permissions.firmId cannot be empty');
    }
    if (request.firstname.isEmpty ||
        request.lastname.isEmpty ||
        request.mail.isEmpty) {
      throw GrpcError.invalidArgument(
          'missing either firstname, lastname, mail');
    }

    if (userPermission.firmId != request.permissions.firmId) {
      throw GrpcError.permissionDenied(
          'you do not have access to firm ${request.permissions.firmId}');
    }

    if (userPermission.userManagementRights.rights
        .none((e) => e == Right.create)) {
      throw GrpcError.permissionDenied(
          'you do not have right to create other users');
    }

    final user = await _isMailAlreadyUsed(mailChecked);
    if (user.userId.isNotEmpty) {
      // Always reject if email exists - force admin to use different email or contact user
      throw GrpcError.invalidArgument('mail ${request.mail} is alreadyUsed');
    }

    return databaseMiddleware<PendingUserResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        final userId = DateTime.now().objectIdString;
        String firmId =
            userPermission.firmId.isEmpty ? userId : userPermission.firmId;
        request.permissions
          ..firmId = firmId
          ..userId = userId;

        final userPrivate = UserPrivate(
          permissions: request.permissions,
          userId: userId,
          mail: mailChecked,
          phone: request.phone,
          firstname: request.firstname,
          lastname: request.lastname,
          firmId: firmId,
          passwordEncrypted: passwordEncrypted,
          mustChangePassword:
              true, // by default passwords here are auto-generated and must be changed on first login
          emailVerificationSent: false, // not handled yet (end of 2025)
          lastUpdatedByuserId: userPermission.userId,
          creationDateUTC: DateTime.now().toUtc().timestampProto,
        );

        final result = await userCollection
            .insertOne(userPrivate.toProto3Json() as Map<String, dynamic>);
        if (result.hasWriteErrors) {
          throw GrpcError.unknown(
              'hasWriteErrors ${result.writeError!.errmsg}');
        }
        final timestamp = DateTime.now().timestampProto;
        if (result.success && result.document != null) {
          final userId = result.document!['userId'];
          //print('userId.runtimeType ${userId.runtimeType}');

          final userPublic = UserPublic.create()
            ..mergeFromProto3Json(
                (userPrivate.toProto3Json() as Map<String, dynamic>),
                ignoreUnknownFields: true);

          return PendingUserResponse(
              statusResponse: StatusResponse()
                ..id = userId
                ..type = StatusResponse_Type.CREATED
                ..timestamp = timestamp,
              userPublic: userPublic);
        } else {
          return PendingUserResponse(
              statusResponse: StatusResponse()
                ..type = StatusResponse_Type.ERROR
                ..timestamp = timestamp);
        }
      } on GrpcError catch (e) {
        log.logRpcError('createPendingUser', e, extra: {
          'mail': request.mail,
        });
        rethrow;
      }
    });
  }

  @override
  Future<Tokens> authenticateWithCredentials(
      ServiceCall? call, Credentials request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('authenticateWithCredentials', requestData: {
      'mail': request.mail,
      'isWebApp': request.isWebApp,
    });

    try {
      final mailAndEncyptedPassword = _checkCredentials(request);

      // * here we will eventually check the subscription validity (1 month free or paid sub)

      final userPermission = await _readUserPermissionsByMailAndPassword(
          call, mailAndEncyptedPassword);
      await _applyHasClosedYearsClaim(userPermission.userPermissions);
      var jwt = JsonWebToken();
      final payload = userPermission.userPermissions.toProto3Json()
              as Map<String, dynamic>? ??
          <String, dynamic>{};
      // Option B: inject top-level user tags into JWT so isServiceAccount
      // (strict rule: tags contains "service_account" and empty firmId) works.
      if (userPermission.tags != null && userPermission.tags!.isNotEmpty) {
        payload['tags'] = userPermission.tags!;
      }

      // Diagnostic logging: Check payload structure before JWT creation
      log.debug('JWT payload before encoding', extra: {
        'payloadKeys': payload.keys.toList(),
        'payloadSize': payload.toString().length,
        'hasNullValues': payload.values.any((v) => v == null),
        'payloadTypes':
            payload.map((k, v) => MapEntry(k, v.runtimeType.toString())),
      });

      jwt.createPayload(
        userPermission.userPermissions.userId,
        expireIn: const Duration(days: 1),
        payload: payload,
      );

      // Diagnostic logging: Check payload after createPayload
      log.debug('JWT payload after createPayload', extra: {
        'payloadKeys': jwt.payload.keys.toList(),
        'payloadSize': jwt.payload.toString().length,
      });

      jwt.sign();
      final accessToken = jwt.sign();

      // Diagnostic logging: Check token after signing
      log.debug('JWT token generated', extra: {
        'tokenLength': accessToken.length,
        'tokenParts': accessToken.split('.').length,
        'tokenPreview': accessToken.length > 100
            ? '${accessToken.substring(0, 50)}...${accessToken.substring(accessToken.length - 50)}'
            : accessToken,
      });
      jwt = JsonWebToken();
      jwt.createPayload(
        userPermission.userPermissions.userId,
        expireIn: Duration(days: 30),
        payload: {
          'userId': userPermission.userPermissions.userId,
          'firmId': userPermission.userPermissions.firmId
        },
      );
      // refresh token only contains userId & firmId
      final refreshToken = jwt.sign();
      _updateUserLastSignIn(userPermission.userPermissions.userId);

      // Handle web authentication - store session and return sessionId
      if (request.isWebApp) {
        final sessionId = await _createWebSession(
          accessToken: accessToken,
          refreshToken: refreshToken,
          userId: userPermission.userPermissions.userId,
          log: log,
        );

        log.info('Web session created', extra: {
          'sessionId': sessionId,
          'userId': userPermission.userPermissions.userId,
        });

        // Return sessionId for web clients (tokens stored server-side)
        final tokens = Tokens(
          sessionId: sessionId,
          mustChangePassword: userPermission.mustChangePassword,
        );
        log.logRpcExit('authenticateWithCredentials');
        return tokens;
      }

      // Standard authentication for mobile/desktop apps - return tokens directly
      final tokens = Tokens(
          accessToken: accessToken,
          refreshToken: refreshToken,
          mustChangePassword: userPermission.mustChangePassword);
      log.logRpcExit('authenticateWithCredentials');
      return tokens;
    } on GrpcError catch (e) {
      log.logRpcError('authenticateWithCredentials', e, extra: {
        'mail': request.mail,
      });
      rethrow;
    } on MongoDartError catch (e) {
      log.logRpcError('authenticateWithCredentials', e, extra: {
        'mail': request.mail,
        'errorType': 'MongoDartError',
      });
      rethrow;
    }
  }

  @override
  Future<Empty> logout(ServiceCall? call, Empty request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('logout');

    try {
      // SessionId is forwarded by Envoy from the session cookie
      final sessionId = _getSessionIdFromMetadata(call);
      if (sessionId != null && sessionId.isNotEmpty) {
        await deleteWebSession(sessionId);
        log.info('Web session invalidated on logout',
            extra: {'sessionId': sessionId});
      }
      // Envoy detects Logout by request path and clears the cookie
      log.logRpcExit('logout');
      return Empty();
    } on GrpcError catch (e) {
      log.logRpcError('logout', e);
      rethrow;
    } on MongoDartError catch (e) {
      log.logRpcError('logout', e, extra: {'errorType': 'MongoDartError'});
      rethrow;
    }
  }

  /// Extracts session ID from gRPC metadata (forwarded by Envoy from cookie)
  String? _getSessionIdFromMetadata(ServiceCall? call) {
    final metadata = call?.clientMetadata;
    if (metadata == null) return null;
    return metadata['x-session-id'] ?? metadata['X-Session-Id'];
  }

  @override
  Future<CreateWebBridgeLinkResponse> createWebBridgeLink(
      ServiceCall? call, CreateWebBridgeLinkRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('createWebBridgeLink', requestData: {
      'productId': request.productId,
      'fiscalYear': request.fiscalYear,
    });

    try {
      final userPermission = isMock
          ? userPermissionIfTest ?? UserPermissions()
          : call.bearer.userPermissions;

      if (userPermission.firmId.isEmpty) {
        throw GrpcError.failedPrecondition('user has no firm');
      }
      if (userPermission.billingRights.rights.any((e) => e == Right.create) ==
          false) {
        throw GrpcError.permissionDenied(
            'user does not have billing right: Right.create');
      }

      final WebBridgeProduct product;
      try {
        product = validateWebBridgeProduct(
          productId: request.productId,
          fiscalYear: request.fiscalYear,
        );
      } on WebBridgeProductError catch (e) {
        throw GrpcError.invalidArgument(e.message);
      }

      final token = _generateBridgeToken();
      final now = DateTime.now().toUtc();
      final expiresAt = now.add(kWebBridgeTokenTtl);

      String url;
      try {
        url = buildWebBridgeUrl(
          webappBaseUrl: AppEnvironment.webappBaseUrl,
          token: token,
          product: product,
        );
      } on WebBridgeProductError catch (e) {
        throw GrpcError.failedPrecondition(e.message);
      }

      await databaseMiddleware(_poolService, (db) async {
        await db.collection(kWebBridgeTokensCollection).insertOne({
          '_id': token,
          'userId': userPermission.userId,
          'firmId': userPermission.firmId,
          'productId': product.productId,
          if (product.fiscalYear != null) 'fiscalYear': product.fiscalYear,
          if (request.returnDeepLink.isNotEmpty)
            'returnDeepLink': request.returnDeepLink,
          'createdAt': now.toIso8601String(),
          'expiresAt': expiresAt,
          'usedAt': null,
        });
      });

      final response = CreateWebBridgeLinkResponse(
        url: url,
        token: token,
        expiresAtUnix: Int64(expiresAt.millisecondsSinceEpoch ~/ 1000),
      );
      log.logRpcExit('createWebBridgeLink');
      return response;
    } on GrpcError catch (e) {
      log.logRpcError('createWebBridgeLink', e);
      rethrow;
    }
  }

  @override
  Future<Tokens> exchangeWebBridgeToken(
      ServiceCall? call, ExchangeWebBridgeTokenRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('exchangeWebBridgeToken');

    try {
      final token = request.token.trim();
      if (token.isEmpty) {
        throw GrpcError.invalidArgument('token is required');
      }

      final now = DateTime.now().toUtc();
      final claimed = await databaseMiddleware<Map<String, dynamic>?>(
          _poolService, (db) async {
        final collection = db.collection(kWebBridgeTokensCollection);
        final doc = await collection.findOne(where.eq('_id', token));
        if (doc == null) {
          return null;
        }
        if (doc['usedAt'] != null) {
          throw GrpcError.unauthenticated('bridge token already used');
        }
        final expiresAt = doc['expiresAt'];
        DateTime? expires;
        if (expiresAt is DateTime) {
          expires = expiresAt.toUtc();
        } else if (expiresAt is String) {
          expires = DateTime.tryParse(expiresAt)?.toUtc();
        }
        if (expires == null || !expires.isAfter(now)) {
          throw GrpcError.unauthenticated('bridge token expired');
        }

        final result = await collection.updateOne(
          where.eq('_id', token).eq('usedAt', null),
          ModifierBuilder().set('usedAt', now.toIso8601String()),
        );
        if (!result.isSuccess || result.nModified < 1) {
          throw GrpcError.unauthenticated('bridge token already used');
        }
        return doc;
      });

      if (claimed == null) {
        throw GrpcError.unauthenticated('invalid bridge token');
      }

      final userId = (claimed['userId'] as String?)?.trim() ?? '';
      if (userId.isEmpty) {
        throw GrpcError.internal('bridge token missing userId');
      }

      final userPrivate = await _checkUserAndProtoIt(userId);
      final userPermissions = UserPermissions.create()
        ..mergeFromProto3Json(
          userPrivate.permissions.toProto3Json() as Map<String, dynamic>,
        );
      await _applyHasClosedYearsClaim(userPermissions);

      final accessJwt = JsonWebToken();
      final payload = userPermissions.toProto3Json() as Map<String, dynamic>? ??
          <String, dynamic>{};
      accessJwt.createPayload(
        userPermissions.userId,
        expireIn: const Duration(days: 1),
        payload: payload,
      );
      final accessToken = accessJwt.sign();

      final refreshJwt = JsonWebToken();
      refreshJwt.createPayload(
        userPermissions.userId,
        expireIn: const Duration(days: 30),
        payload: {
          'userId': userPermissions.userId,
          'firmId': userPermissions.firmId,
        },
      );
      final refreshToken = refreshJwt.sign();

      final sessionId = await _createWebSession(
        accessToken: accessToken,
        refreshToken: refreshToken,
        userId: userPermissions.userId,
        log: log,
      );

      final tokens = Tokens(sessionId: sessionId);
      log.logRpcExit('exchangeWebBridgeToken');
      return tokens;
    } on GrpcError catch (e) {
      log.logRpcError('exchangeWebBridgeToken', e);
      rethrow;
    }
  }

  /// Cryptographically secure URL-safe token for App->Web bridge links.
  String _generateBridgeToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  /// Internal endpoint used by Envoy to retrieve session data
  /// Called by Envoy's Lua script when a session cookie is present
  /// Path: /weebi.fence.service.FenceService/getSessionInternal
  @override
  Future<Tokens> getSessionInternal(
      ServiceCall? call, SessionRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('getSessionInternal',
        requestData: {'sessionId': request.sessionId});

    try {
      // Validate Envoy authentication (API key)
      final apiKey = call?.clientMetadata?['x-api-key'];
      if (apiKey != AppEnvironment.envoyApiKey) {
        log.logRpcError(
          'getSessionInternal',
          GrpcError.permissionDenied('Invalid Envoy API key'),
          extra: {'note': 'Only Envoy should call this internal RPC'},
        );
        throw GrpcError.permissionDenied('Invalid API key for internal RPC');
      }

      if (request.sessionId.isEmpty) {
        log.debug('getSessionInternal called with empty sessionId');
        throw GrpcError.invalidArgument('Session ID required');
      }

      log.info('Envoy querying session', extra: {
        'sessionId': request.sessionId,
        'caller': 'envoy_lua_injector',
      });

      // Query MongoDB for the session
      final session = await databaseMiddleware(_poolService, (db) async {
        return await db
            .collection('web_sessions')
            .findOne({'_id': request.sessionId});
      });

      if (session == null) {
        log.info('Session not found', extra: {
          'sessionId': request.sessionId,
          'action': 'envoy_skips_jwt_injection',
        });
        throw GrpcError.notFound('Session not found');
      }

      final expiresAt = session['expiresAt'];
      if (expiresAt != null) {
        final expiresAtDateTime = expiresAt is DateTime
            ? expiresAt
            : DateTime.parse(expiresAt.toString());
        if (DateTime.now().isAfter(expiresAtDateTime)) {
          log.info('Session expired', extra: {
            'sessionId': request.sessionId,
            'expiresAt': expiresAtDateTime.toIso8601String(),
            'now': DateTime.now().toIso8601String(),
            'action': 'envoy_skips_jwt_injection',
          });
          throw GrpcError.failedPrecondition('Session expired');
        }
      }

      var jwt = session['jwt'] as String? ?? '';
      var refreshToken = session['refreshToken'] as String? ?? '';

      if (jwt.isEmpty) {
        log.error('Session corrupted - no JWT', extra: {
          'sessionId': request.sessionId,
          'action': 'envoy_will_return_500',
        });
        throw GrpcError.internal('Session data corrupted: missing JWT');
      }

      if (_accessJwtShouldRefresh(jwt)) {
        final userId = (session['userId'] as String?)?.trim() ?? '';
        if (userId.isEmpty) {
          throw GrpcError.failedPrecondition('Session expired');
        }
        final minted = await _mintTokensForUserId(userId);
        jwt = minted.accessToken;
        refreshToken = minted.refreshToken;
        log.info('Refreshed access JWT during session lookup', extra: {
          'sessionId': request.sessionId,
          'userId': userId,
        });
      }

      final now = DateTime.now();
      final newExpiresAt = now.add(webSessionTtl);
      await databaseMiddleware(_poolService, (db) async {
        await db.collection('web_sessions').update(
              where.eq('_id', request.sessionId),
              ModifierBuilder()
                  .set('jwt', jwt)
                  .set('refreshToken', refreshToken)
                  .set('expiresAt', newExpiresAt)
                  .set('lastAccessed', now.toIso8601String()),
            );
      });

      log.info('Session validated - JWT will be injected by Envoy', extra: {
        'sessionId': request.sessionId,
        'userId': session['userId'],
        'jwtLength': jwt.length,
        'hasRefreshToken': refreshToken.isNotEmpty,
        'expiresAt': newExpiresAt.toIso8601String(),
      });

      return Tokens(
        accessToken: jwt,
        refreshToken: refreshToken,
      );
    } on GrpcError catch (e) {
      if (e.code == StatusCode.notFound ||
          e.code == StatusCode.failedPrecondition) {
        log.info('getSessionInternal session miss', extra: {
          'errorCode': e.code,
          'message': e.message,
        });
      } else {
        log.logRpcError('getSessionInternal', e, extra: {
          'errorCode': e.code,
        });
      }
      rethrow;
    } catch (e) {
      log.error('Unexpected error in getSessionInternal', error: e, extra: {
        'sessionId': request.sessionId,
        'action': 'envoy_will_return_500',
      });
      throw GrpcError.internal('Failed to retrieve session: $e');
    }
  }

  bool _accessJwtShouldRefresh(String jwt) {
    try {
      final token = JsonWebToken.parse(jwt);
      if (!token.verify()) return true;
      final exp = token.exp;
      if (exp == null) return true;
      final expiresAt = DateTime.fromMillisecondsSinceEpoch(exp * 1000);
      return expiresAt.difference(DateTime.now()) <= accessJwtRefreshSkew;
    } catch (_) {
      return true;
    }
  }

  ({String accessToken, String refreshToken}) _signUserTokens(
    UserPermissions permissions, {
    List<String>? tags,
  }) {
    var jwt = JsonWebToken();
    final payload =
        permissions.toProto3Json() as Map<String, dynamic>? ??
            <String, dynamic>{};
    if (tags != null && tags.isNotEmpty) {
      payload['tags'] = tags;
    }
    jwt.createPayload(
      permissions.userId,
      expireIn: accessJwtTtl,
      payload: payload,
    );
    final accessToken = jwt.sign();
    jwt = JsonWebToken();
    jwt.createPayload(
      permissions.userId,
      expireIn: refreshJwtTtl,
      payload: {
        'userId': permissions.userId,
        'firmId': permissions.firmId,
      },
    );
    return (accessToken: accessToken, refreshToken: jwt.sign());
  }

  Future<({String accessToken, String refreshToken})> _mintTokensForUserId(
      String userId) async {
    final read = await _readUserPrivateAndTags(userId);
    // Heal nested permissions.firmId from document when clients wiped it.
    coalesceUserIdentity(
      read.user.permissions,
      documentFirmId: read.user.firmId,
      existing: read.user.permissions,
    );
    await _applyHasClosedYearsClaim(read.user.permissions);

    var jwt = JsonWebToken();
    final payload =
        read.user.permissions.toProto3Json() as Map<String, dynamic>? ??
            <String, dynamic>{};
    if (read.tags != null && read.tags!.isNotEmpty) {
      payload['tags'] = read.tags!;
    }
    jwt.createPayload(
      read.user.userId,
      expireIn: accessJwtTtl,
      payload: payload,
    );
    final accessToken = jwt.sign();

    jwt = JsonWebToken();
    jwt.createPayload(
      read.user.userId,
      expireIn: refreshJwtTtl,
      payload: {
        'userId': read.user.userId,
        'firmId': read.user.permissions.firmId,
      },
    );
    return (accessToken: accessToken, refreshToken: jwt.sign());
  }

  Future<void> _updateUserLastSignIn(String userId) async {
    return databaseMiddleware(_poolService, (db) async {
      try {
        final lastSignin = DateTime.now().timestampProto;
        final dd = lastSignin.toProto3Json();
        await db.collection(userCollectionName).update(
              where.eq('userId', userId),
              ModifierBuilder().set('lastSignIn', dd),
            );
      } catch (e) {
        log('eroor $e');
        rethrow;
      }
    });
  }

  /// Creates a web session for browser-based clients
  /// Stores JWT tokens server-side and returns a sessionId
  Future<String> _createWebSession({
    required String accessToken,
    required String refreshToken,
    required String userId,
    WeebiLoggerWithContext? log,
  }) async {
    return databaseMiddleware(_poolService, (db) async {
      try {
        // Generate unique session ID using UUID v4
        final sessionId = _generateSessionId();
        final now = DateTime.now();
        final expiresAt = now.add(webSessionTtl);

        final sessionDoc = {
          '_id': sessionId,
          'jwt': accessToken,
          'refreshToken': refreshToken,
          'userId': userId,
          'createdAt': now.toIso8601String(),
          'expiresAt': expiresAt, // BSON Date for MongoDB TTL index
          'lastAccessed': now.toIso8601String(),
        };

        await db.collection('web_sessions').insertOne(sessionDoc);

        if (log != null) {
          log.debug('Web session stored in MongoDB', extra: {
            'sessionId': sessionId,
            'userId': userId,
            'expiresAt': expiresAt.toIso8601String(),
          });
        } else {
          _logger.debug('Web session stored in MongoDB', extra: {
            'sessionId': sessionId,
            'userId': userId,
            'expiresAt': expiresAt.toIso8601String(),
          });
        }

        return sessionId;
      } catch (e) {
        if (log != null) {
          log.error('Failed to create web session', error: e, extra: {
            'userId': userId,
          });
        } else {
          _logger.error('Failed to create web session', error: e, extra: {
            'userId': userId,
          });
        }
        rethrow;
      }
    });
  }

  /// Updates an existing web session with refreshed tokens.
  Future<void> _updateWebSession({
    required String sessionId,
    required String accessToken,
    required String refreshToken,
    WeebiLoggerWithContext? log,
  }) async {
    return databaseMiddleware(_poolService, (db) async {
      try {
        final now = DateTime.now();
        final expiresAt = now.add(webSessionTtl);

        await db.collection('web_sessions').update(
              where.eq('_id', sessionId),
              ModifierBuilder()
                  .set('jwt', accessToken)
                  .set('refreshToken', refreshToken)
                  .set('expiresAt', expiresAt)
                  .set('lastAccessed', now.toIso8601String()),
            );

        final updated = await db
            .collection('web_sessions')
            .findOne(where.eq('_id', sessionId));
        if (updated == null) {
          throw GrpcError.notFound('Session not found');
        }

        if (log != null) {
          log.debug('Web session updated in MongoDB', extra: {
            'sessionId': sessionId,
            'expiresAt': expiresAt.toIso8601String(),
          });
        } else {
          _logger.debug('Web session updated in MongoDB', extra: {
            'sessionId': sessionId,
            'expiresAt': expiresAt.toIso8601String(),
          });
        }
      } catch (e) {
        if (log != null) {
          log.error('Failed to update web session', error: e, extra: {
            'sessionId': sessionId,
          });
        } else {
          _logger.error('Failed to update web session', error: e, extra: {
            'sessionId': sessionId,
          });
        }
        rethrow;
      }
    });
  }

  /// Generates a cryptographically secure session ID
  String _generateSessionId() {
    // Generate a UUID-like session ID using random bytes
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));

    // Convert to hex string (32 characters)
    final hexString =
        bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

    // Format as UUID (8-4-4-4-12)
    return '${hexString.substring(0, 8)}-${hexString.substring(8, 12)}-${hexString.substring(12, 16)}-${hexString.substring(16, 20)}-${hexString.substring(20, 32)}';
  }

  /// Retrieves JWT from sessionId (called by Envoy proxy)
  /// Updates lastAccessed timestamp
  Future<String?> getJwtFromSession(String sessionId) async {
    return databaseMiddleware(_poolService, (db) async {
      try {
        final session = await db.collection('web_sessions').findOne(
              where.eq('_id', sessionId),
            );

        if (session == null) {
          _logger.warning('Session not found', extra: {'sessionId': sessionId});
          return null;
        }

        // Check if session is expired (expiresAt stored as BSON Date or ISO string)
        final expiresAtValue = session['expiresAt'];
        final expiresAt = expiresAtValue is DateTime
            ? expiresAtValue
            : DateTime.parse(expiresAtValue as String);
        if (DateTime.now().isAfter(expiresAt)) {
          _logger.warning('Session expired', extra: {
            'sessionId': sessionId,
            'expiresAt': expiresAt.toIso8601String(),
          });
          // Clean up expired session
          await db
              .collection('web_sessions')
              .deleteOne(where.eq('_id', sessionId));
          return null;
        }

        // Update last accessed time
        await db.collection('web_sessions').update(
              where.eq('_id', sessionId),
              ModifierBuilder()
                  .set('lastAccessed', DateTime.now().toIso8601String()),
            );

        return session['jwt'] as String;
      } catch (e) {
        _logger.error('Failed to retrieve JWT from session', error: e, extra: {
          'sessionId': sessionId,
        });
        return null;
      }
    });
  }

  /// Deletes a web session (logout)
  Future<void> deleteWebSession(String sessionId) async {
    return databaseMiddleware(_poolService, (db) async {
      try {
        await db
            .collection('web_sessions')
            .deleteOne(where.eq('_id', sessionId));
        _logger.info('Web session deleted', extra: {'sessionId': sessionId});
      } catch (e) {
        _logger.error('Failed to delete web session', error: e, extra: {
          'sessionId': sessionId,
        });
        rethrow;
      }
    });
  }

  /// Revokes all web sessions for a specific user
  Future<void> _revokeAllUserSessions(String userId, Db db) async {
    try {
      final result = await db
          .collection('web_sessions')
          .deleteMany(where.eq('userId', userId));
      if (result.nRemoved > 0) {
        _logger.info('Web sessions revoked for user', extra: {
          'userId': userId,
          'revokedCount': result.nRemoved,
        });
      }
    } catch (e) {
      _logger.error('Failed to revoke web sessions for user',
          error: e, extra: {'userId': userId});
      // We don't rethrow here to avoid failing the main operation (e.g. password reset)
      // as the password update itself was successful.
    }
  }

  /// Cleans up expired web sessions (fallback when TTL index hasn't run yet)
  /// Note: With TTL index on expiresAt (BSON Date), MongoDB auto-deletes. This is a safety net.
  Future<int> cleanupExpiredSessions() async {
    return databaseMiddleware(_poolService, (db) async {
      try {
        final now = DateTime.now(); // BSON Date comparison
        final result = await db.collection('web_sessions').deleteMany(
              where.lt('expiresAt', now),
            );

        final deletedCount = result.nRemoved;
        if (deletedCount > 0) {
          _logger.info('Cleaned up expired sessions', extra: {
            'deletedCount': deletedCount,
          });
        }

        return deletedCount;
      } catch (e) {
        _logger.error('Failed to cleanup expired sessions', error: e);
        return 0;
      }
    });
  }

  MailAndEncyptedPassword _checkCredentials(Credentials request) =>
      MailAndEncyptedPassword(
        mail: _checkMail(request.mail),
        passwordEncrypted: _checkAndEncryptPassword(request.password),
      );
  String _checkMail(String mail) {
    if (mail.isEmpty) {
      throw GrpcError.invalidArgument('mail isEmpty');
    }
    final trimmed = mail.trim();
    if (RegExpWeebi.mailFormat.hasMatch(trimmed) == false) {
      throw GrpcError.invalidArgument('incorrect mail format');
    }
    return trimmed;
  }

  /// Case-insensitive mail lookup (emails are not case-sensitive per RFC 5321)
  SelectorBuilder _selectByMail(String mail) => where.match(
        'mail',
        r'^' + RegExp.escape(mail.trim()) + r'$',
        caseInsensitive: true,
      );

  String _checkAndEncryptPassword(String password) {
    if (password.isEmpty || password.length < 3) {
      throw GrpcError.invalidArgument('password is a bit too short');
    }
    return Encrypter(password).encrypted;
  }

  @override
  Future<Tokens> authenticateWithRefreshToken(
      ServiceCall? call, RefreshToken request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('authenticateWithRefreshToken',
        requestData: {'isWebApp': request.isWebApp});

    try {
      String refreshToken = request.refreshToken;

      // In web app mode, if the refresh token is not provided in the request,
      // try to retrieve it from the server-side session.
      if (request.isWebApp && refreshToken.isEmpty) {
        final sessionId = _getSessionIdFromMetadata(call);
        if (sessionId != null && sessionId.isNotEmpty) {
          final session = await databaseMiddleware(_poolService, (db) async {
            return await db
                .collection('web_sessions')
                .findOne({'_id': sessionId});
          });

          if (session != null) {
            final sessionRefreshToken = session['refreshToken'] as String?;
            if (sessionRefreshToken != null && sessionRefreshToken.isNotEmpty) {
              refreshToken = sessionRefreshToken;
              log.debug('Using refresh token from session',
                  extra: {'sessionId': sessionId});
            }
          }
        }
      }

      if (refreshToken.isEmpty) {
        throw GrpcError.unauthenticated('refresh token is empty');
      }

      final jwtRefresh = JsonWebToken.parse(refreshToken);
      if (!jwtRefresh.verify()) {
        throw GrpcError.unauthenticated('invalid jwtRefresh ');
      }
      final read = await _readUserPrivateAndTags(jwtRefresh.sub);
      final userPrivate = read.user;
      await _applyHasClosedYearsClaim(userPrivate.permissions);

      var jwt = JsonWebToken();
      final payload =
          userPrivate.permissions.toProto3Json() as Map<String, dynamic>? ??
              <String, dynamic>{};
      if (read.tags != null && read.tags!.isNotEmpty) {
        payload['tags'] = read.tags!;
      }
      jwt.createPayload(
        userPrivate.userId,
        expireIn: const Duration(days: 1),
        payload: payload,
      );
      jwt.sign();
      final accessToken = jwt.sign();
      jwt = JsonWebToken();
      jwt.createPayload(userPrivate.userId,
          expireIn: Duration(days: 30),
          payload: {
            'userId': userPrivate.userId,
            //'firmId': userPrivate.firmId
          });
      // refresh token only contains userId
      final newResfreshToken = jwt.sign();
      await _updateUserLastSignIn(userPrivate.userId);

      // Handle web app mode: store session in MongoDB
      if (request.isWebApp) {
        final existingSessionId = _getSessionIdFromMetadata(call);
        if (existingSessionId != null && existingSessionId.isNotEmpty) {
          await _updateWebSession(
            sessionId: existingSessionId,
            accessToken: accessToken,
            refreshToken: newResfreshToken,
            log: log,
          );

          log.info('Web session refreshed (updated)', extra: {
            'sessionId': existingSessionId,
            'userId': userPrivate.userId,
          });

          log.logRpcExit('authenticateWithRefreshToken');
          return Tokens(
            sessionId: existingSessionId,
            mustChangePassword: false,
          );
        }

        final sessionId = await _createWebSession(
          accessToken: accessToken,
          refreshToken: newResfreshToken,
          userId: userPrivate.userId,
          log: log,
        );

        log.info('Web session refreshed (created)', extra: {
          'sessionId': sessionId,
          'userId': userPrivate.userId,
        });

        log.logRpcExit('authenticateWithRefreshToken');
        return Tokens(
          sessionId: sessionId,
          mustChangePassword: false,
        );
      }

      // Standard (non-web) mode: return tokens directly
      final tokens =
          Tokens(accessToken: accessToken, refreshToken: newResfreshToken);
      log.logRpcExit('authenticateWithRefreshToken');
      return tokens;
    } on GrpcError catch (e) {
      log.logRpcError('authenticateWithRefreshToken', e);
      rethrow;
    }
  }

  Future<({UserPrivate user, List<String>? tags})> _readUserPrivateAndTags(
      String userId) async {
    return databaseMiddleware<({UserPrivate user, List<String>? tags})>(
        _poolService, (db) async {
      try {
        final doc = await db
            .collection(userCollectionName)
            .findOne(where.eq('userId', userId));
        if (doc == null) {
          throw GrpcError.notFound('userId $userId');
        }
        final user = UserPrivate()
          ..mergeFromProto3Json(doc, ignoreUnknownFields: true);
        final rawTags = doc['tags'];
        final List<String>? tags = rawTags is List
            ? rawTags.map((e) => e?.toString()).whereType<String>().toList()
            : null;
        return (
          user: user,
          tags: tags?.isEmpty == true ? null : tags,
        );
      } on GrpcError catch (e) {
        log('$e');
        rethrow;
      }
    });
  }

  Future<PermissionAndSillyBoolean> _readUserPermissionsByMailAndPassword(
      ServiceCall? call, MailAndEncyptedPassword request) async {
    return databaseMiddleware<PermissionAndSillyBoolean>(_poolService,
        (db) async {
      final selector =
          _selectByMail(request.mail).eq('password', request.passwordEncrypted);
      try {
        final userPrivateMongo =
            await db.collection(userCollectionName).findOne(selector);
        if (userPrivateMongo == null) {
          /*  final resultMail =
            await userCollection.findOne(where.eq('mail', request.mail));
        if (resultMail == null) {
          throw GrpcError.notFound();
        } else */
          // ! deliberately do not give wrong password info for security reason
          throw GrpcError.invalidArgument('incorrect login or password');
        }
        final userPrivate = UserPrivate()
          ..mergeFromProto3Json(userPrivateMongo, ignoreUnknownFields: true);
        final userPermission = UserPermissions.create()
          ..mergeFromProto3Json(
              userPrivate.permissions.toProto3Json() as Map<String, dynamic>);
        // Heal nested permissions.firmId from document when clients wiped it.
        coalesceUserIdentity(
          userPermission,
          documentFirmId: userPrivate.firmId,
          existing: userPrivate.permissions,
        );
        // Option B: pass top-level user "tags" through so they can be injected
        // into the JWT payload (UserPermissions proto has no tags field).
        final rawTags = userPrivateMongo['tags'];
        final List<String>? tags = rawTags is List
            ? rawTags.map((e) => e?.toString()).whereType<String>().toList()
            : null;
        return PermissionAndSillyBoolean(
            userPermissions: userPermission,
            mustChangePassword: userPrivate.mustChangePassword,
            tags: tags?.isEmpty == true ? null : tags);
      } on GrpcError catch (e) {
        log('$e');
        rethrow;
      }
    });
  }

  Future<UserPrivate> _checkUserAndProtoIt(String userId) async {
    return databaseMiddleware<UserPrivate>(_poolService, (db) async {
      final userMongo = await db
          .collection(userCollectionName)
          .findOne(where.eq('userId', userId));
      if (userMongo == null) {
        throw GrpcError.notFound('user not found');
      }
      return UserPrivate.create()
        ..mergeFromProto3Json(userMongo, ignoreUnknownFields: true);
    });
  }

  @override
  Future<StatusResponse> updateOneUser(
      ServiceCall? call, UserPublic request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('updateOneUser', requestData: {
      'userId': request.userId,
    });

    if (request.userId.isEmpty) {
      throw GrpcError.invalidArgument('userId cannot be empty');
    }
    if (request.userId != request.permissions.userId) {
      throw GrpcError.invalidArgument(
          'request.userId != user.permissions.userId');
    }
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    if (userPermission.userManagementRights.rights
            .any((e) => e == Right.update) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to update users');
    }

    final userPrivate = await _checkUserAndProtoIt(request.permissions.userId);
    if (userPrivate.firmId.isNotEmpty &&
        userPrivate.firmId != userPermission.firmId) {
      throw GrpcError.permissionDenied(
          'user cannot be updated because it belongs to a different firm');
    }
    // Sparse client payloads (e.g. access-only) omit firmId; preserve identity.
    coalesceUserIdentity(
      request.permissions,
      documentFirmId: userPrivate.firmId,
      existing: userPrivate.permissions,
    );
    return _updateUserDBExec(request);
  }

  @override
  Future<ReadOneUserResponse> readOneUser(
      ServiceCall? call, UserId request) async {
    final log = _logger.withContext(call);
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    // In BFF mode the browser authenticates with a session cookie. The client
    // can ask for "me" by omitting userId; Envoy has already resolved the
    // session into bearer permissions before the RPC reaches this service.
    final requestedUserId =
        request.userId.isEmpty ? userPermission.userId : request.userId;

    log.logRpcEntry('readOneUser', requestData: {
      'userId': requestedUserId,
      'requestedUserIdWasEmpty': request.userId.isEmpty,
    });

    final isReadingOwnUser = userPermission.userId == requestedUserId;

    if (isReadingOwnUser == false &&
        userPermission.userManagementRights.rights
            .none((e) => e == Right.read)) {
      throw GrpcError.permissionDenied(
          'user does not have right to read other users');
    }
    return databaseMiddleware<ReadOneUserResponse>(_poolService, (db) async {
      try {
        // Tenant isolation:
        // - users may always read themselves;
        // - reading another user requires userManagement.read above;
        // - other-user reads are scoped to the caller's firm at query time so
        //   knowing another firm's userId does not reveal that the user exists.
        // If the target user exists but belongs to another firm, Mongo returns no document and the code falls through to:
        // throw GrpcError.notFound('user not found');
        final selector = where.eq('userId', requestedUserId);
        if (isReadingOwnUser == false) {
          if (userPermission.firmId.isEmpty) {
            throw GrpcError.permissionDenied('user does not belong to a firm');
          }
          selector.eq('firmId', userPermission.firmId);
        }

        final userMongo =
            await db.collection(userCollectionName).findOne(selector);
        if (userMongo == null) {
          throw GrpcError.notFound('user not found');
        }

        final userFound = UserPublic.create()
          ..mergeFromProto3Json(userMongo, ignoreUnknownFields: true);

        if (isReadingOwnUser) {
          return ReadOneUserResponse(
              user: userFound,
              statusResponse:
                  StatusResponse(type: StatusResponse_Type.SUCCESS));
        }

        // if requestor has limited access we check that the userFound belongs to his/her fence
        if (userPermission.fullAccess.hasFullAccess == false) {
          // if userFound has no access then it is visible and will be returned
          // allowing managers to easily redefine their accesses
          if (userFound.permissions.limitedAccess.chainIds.ids.isNotEmpty ||
              userFound.permissions.limitedAccess.boutiqueIds.ids.isNotEmpty) {
            // need to filter to display only users that are within requestor's "fence"
            // iterator over requestor's chains
            for (final visibleChain
                in userPermission.limitedAccess.chainIds.ids) {
              if (userFound.permissions.limitedAccess.chainIds.ids
                  .none((chainId) => chainId == visibleChain)) {
                return ReadOneUserResponse.create()
                  ..statusResponse = StatusResponse(
                      type: StatusResponse_Type.ERROR,
                      message:
                          'one user found but belong to a different chain');
              } else {
                // userFound && request share at least one chain
                // we iterate over the requestor available boutiques
                for (final visibleBoutiques
                    in userPermission.limitedAccess.boutiqueIds.ids) {
                  if (userFound.permissions.limitedAccess.boutiqueIds.ids
                      .none((id) => id == visibleBoutiques)) {
                    return ReadOneUserResponse.create()
                      ..statusResponse = StatusResponse(
                          type: StatusResponse_Type.ERROR,
                          message:
                              'one user found in the same chain but in a boutique beyond your access');
                  }
                }
              }
            }
          }
        }
        // password will not be passed because does not exist in Userpublic
        return ReadOneUserResponse(
            user: userFound,
            statusResponse: StatusResponse(type: StatusResponse_Type.SUCCESS));
      } on GrpcError catch (e) {
        log.logRpcError('readOneUser', e, extra: {
          'requestedUserId': requestedUserId,
          'requestedUserIdWasEmpty': request.userId.isEmpty,
        });
        rethrow;
      } on MongoDartError catch (e) {
        log.logRpcError('readOneUser', e, extra: {
          'requestedUserId': requestedUserId,
          'requestedUserIdWasEmpty': request.userId.isEmpty,
          'errorType': 'MongoDartError',
        });
        rethrow;
      }
    });
  }

  ///  chain rights encompass device pairing, not boutique update rights
  ///  right.create is the right to generate a code for pairing device
  @override
  Future<CodeForPairingDevice> generateCodeForPairingDevice(
      ServiceCall? call, ChainIdAndboutiqueId request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('generateCodeForPairingDevice', requestData: {
      'chainId': request.chainId,
      'boutiqueId': request.boutiqueId,
    });

    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    // chain rights encompass device pairing
    if (userPermission.chainRights.rights.any((e) => e == Right.create) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to pair device (missing chainRights)');
    }
    if (userPermission.isChainAccessible(request.chainId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from chain ${request.chainId}');
    }
    // check that chainId exists if not found error thrown by _checkOneChainAndProtoIt
    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);
    // check that boutiqueid exists
    if (chain.boutiques.none((b) => b.boutiqueId == request.boutiqueId)) {
      throw GrpcError.notFound('unknown boutiqueId ${request.boutiqueId}');
    }

    var code = 0;
    var d = CodeForPairingDevice.create();
    do {
      code = _createCode();
      d = await _findCode(code);
    } while (code == d.code);

    return databaseMiddleware<CodeForPairingDevice>(_poolService, (db) async {
      try {
        /// make sure we do not use an already existing code

        final temp = CodeForPairingDevice.create()
          ..userId = userPermission.userId
          ..firmId = userPermission.firmId
          ..chainId = request.chainId
          ..boutiqueId = request.boutiqueId
          ..code = code
          ..timestampUTC = DateTime.now().timestampProto;

        final result = await db
            .collection(pairingCodesCollectionName)
            .insertOne(temp.toProto3Json() as Map<String, dynamic>);
        if (result.hasWriteErrors) {
          throw GrpcError.unknown(
              'hasWriteErrors ${result.writeError!.errmsg}');
        }
        if (result.success && result.document != null) {
          return temp;
        } else {
          throw GrpcError.unknown('mongo error generateCodeForPairingDevice');
        }
      } on GrpcError catch (e) {
        log.logRpcError('generateCodeForPairingDevice', e);
        rethrow;
      } catch (e, stacktrace) {
        log.logRpcError('generateCodeForPairingDevice', e,
            stackTrace: stacktrace);
        throw GrpcError.unknown('$e');
      }
    });
  }

  int _createCode() {
    final random = Random();
    return random.nextInt(900000) + 100000;
  }

  Future<CodeForPairingDevice> _findCode(int code) async {
    return databaseMiddleware<CodeForPairingDevice>(_poolService, (db) async {
      try {
        final d = await db
            .collection(pairingCodesCollectionName)
            .findOne(where.eq('code', code));
        return CodeForPairingDevice.create()
          ..mergeFromProto3Json(d, ignoreUnknownFields: true);
      } on MongoDartError catch (e) {
        _logger.error('Error finding code in database', error: e);
        rethrow;
      }
    });
  }

  /// no specific kind of permission for creating the device as code is required in the payload
  /// this code comes from .generateCodeForPairingDevice()
  /// which requires ChainRights.rights.contains(Right.create)
  /// mitigating the risk of a device added without admin consent
  /// The device is created in the boutique's chain with a true status
  /// so admin will not need to re-approve device
  /// in case of unlikely code leak admin can still disable/delete device
  @override
  Future<CreateDeviceResponse> createDevice(
      ServiceCall? call, PendingDeviceRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('createDevice', requestData: {
      'code': request.code,
      'hardwareInfo': {
        'serialNumber': request.hardwareInfo.serialNumber,
      },
    });

    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    return databaseMiddleware<CreateDeviceResponse>(_poolService, (db) async {
      final pairingCodesCollection = db.collection(pairingCodesCollectionName);
      final userMongo = await db
          .collection(userCollectionName)
          .findOne(where.eq('userId', userPermission.userId));
      if (userMongo == null) {
        throw GrpcError.notFound('user ${userPermission.userId} not found');
      }

      final pairingResp = await _findCode(request.code);
      if (pairingResp.code == 0) {
        return CreateDeviceResponse(
            statusResponse: StatusResponse(
                type: StatusResponse_Type.ERROR,
                message: 'code no match',
                timestamp: DateTime.now().timestampProto));
      }
      if (pairingResp.firmId != userPermission.firmId) {
        throw GrpcError.permissionDenied(
            'user cannot access data from firmId ${pairingResp.firmId}');
      }

      try {
        // get chain info
        final chain = await _checkOneChainAndProtoIt(
            pairingResp.firmId, pairingResp.chainId);

        final boutiqueIndex = chain.boutiques.indexWhere((btq) =>
            btq.chainId == pairingResp.chainId &&
            btq.boutiqueId == pairingResp.boutiqueId);

        if (boutiqueIndex == -1) {
          throw GrpcError.notFound(
              'no boutique found with this info chainId ${pairingResp.chainId} btqId ${pairingResp.boutiqueId}');
        }

        // Check for duplicate devices based on hardware info
        final boutique = chain.boutiques[boutiqueIndex];

        // Check 1: Serial number duplicates (most reliable)
        final existingDeviceBySerial =
            boutique.devices.firstWhereOrNull((device) {
          final hwInfo = device.hardwareInfo;
          final requestHwInfo = request.hardwareInfo;

          return hwInfo.serialNumber.isNotEmpty &&
              requestHwInfo.serialNumber.isNotEmpty &&
              hwInfo.serialNumber == requestHwInfo.serialNumber;
        });

        // Handle existing device by serial number (most reliable match)
        if (existingDeviceBySerial != null) {
          // Device re-enrollment case - return existing device info to allow mobile app to proceed
          log.info('Device re-enrollment detected: serial already exists',
              extra: {'serialNumber': request.hardwareInfo.serialNumber});

          return CreateDeviceResponse(
              statusResponse: StatusResponse(
                  type: StatusResponse_Type.CREATED,
                  timestamp: DateTime.now().timestampProto,
                  message:
                      'Device re-enrolled - found existing device with same serial number (${request.hardwareInfo.serialNumber})'),
              firmId: chain.firmId,
              chainId: chain.chainId,
              boutiqueId: existingDeviceBySerial.boutiqueId,
              deviceId: existingDeviceBySerial.deviceId);
        }

        // Check 2: Name + Brand + OS combination duplicates (fallback for devices without serial)
        final existingDeviceBySpecs =
            boutique.devices.firstWhereOrNull((device) {
          final hwInfo = device.hardwareInfo;
          final requestHwInfo = request.hardwareInfo;

          // Only check this if at least one device doesn't have a serial number
          final currentHasNoSerial = hwInfo.serialNumber.isEmpty;
          final requestHasNoSerial = requestHwInfo.serialNumber.isEmpty;

          if (!currentHasNoSerial && !requestHasNoSerial) {
            return false; // Both have serials, already checked above
          }

          return hwInfo.name.isNotEmpty &&
              requestHwInfo.name.isNotEmpty &&
              hwInfo.name == requestHwInfo.name &&
              hwInfo.brand == requestHwInfo.brand &&
              hwInfo.baseOS == requestHwInfo.baseOS;
        });

        // Handle existing device by specs (less reliable match)
        if (existingDeviceBySpecs != null) {
          // Device re-enrollment case - return existing device info to allow mobile app to proceed
          log.info('Device re-enrollment detected: specs already exist',
              extra: {
                'name': request.hardwareInfo.name,
                'brand': request.hardwareInfo.brand,
              });

          return CreateDeviceResponse(
              statusResponse: StatusResponse(
                  type: StatusResponse_Type.CREATED,
                  timestamp: DateTime.now().timestampProto,
                  message:
                      'Device re-enrolled - found existing device with same specifications (${request.hardwareInfo.name} - ${request.hardwareInfo.brand})'),
              firmId: chain.firmId,
              chainId: chain.chainId,
              boutiqueId: existingDeviceBySpecs.boutiqueId,
              deviceId: existingDeviceBySpecs.deviceId);
        }

        // No existing device found - create new one
        final device = Device.create()
          ..status = true
          ..password = ''
          ..timestamp = DateTime.now().timestampProto
          ..boutiqueId = pairingResp.boutiqueId
          ..chainId = pairingResp.chainId
          ..deviceId = DateTime.now().objectIdString
          ..hardwareInfo = request.hardwareInfo;

        chain.boutiques[boutiqueIndex].devices.add(device);

        final result = await _updateOneChainDBExec(chain, log: log);

        // _cleanPairingCodes
        // delete the already used code
        await pairingCodesCollection.deleteOne(where.eq('code', request.code));
        // if 10% of the numbers are attributed
        // clean codes older than 10 days
        final countCodes = await pairingCodesCollection.count();
        if (countCodes > 10000) {
          final selector = where.lt(
              'timestampUTC',
              DateTime.now()
                  .subtract(const Duration(days: 10))
                  .toIso8601String());
          await pairingCodesCollection.deleteMany(selector);
        }

        return CreateDeviceResponse(
            statusResponse: StatusResponse(
                type: StatusResponse_Type.CREATED, timestamp: result.timestamp),
            firmId: chain.firmId,
            chainId: chain.chainId,
            boutiqueId: device.boutiqueId,
            deviceId: device.deviceId);
      } on GrpcError catch (e) {
        log.logRpcError('createDevice', e);
        rethrow;
      }
    });
  }

  @override
  Future<StatusResponse> updateDevicePassword(
      ServiceCall? call, UpdateDevicePasswordRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('updateDevicePassword', requestData: {
      'chainId': request.chainId,
      'deviceId': request.device.deviceId
    });
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    // chain rights encompass device pairing
    if (userPermission.chainRights.rights.any((e) => e == Right.update) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to pair device (missing chainRights)');
    }
    if (userPermission.isChainAccessible(request.chainId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from chain ${request.chainId}');
    }

    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);

    final boutiqueIndexAndDeviceIndex =
        chain.boutiqueIndexAndDeviceIndex(request.device);

    chain
        .boutiques[boutiqueIndexAndDeviceIndex.boutiqueIndex]
        .devices[boutiqueIndexAndDeviceIndex.deviceIndex]
        .password = request.device.password;

    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        final result = await userCollection.replaceOne(
          where.eq('firmId', chain.firmId).eq('chainid', chain.chainId),
          chain.toProto3Json() as Map<String, dynamic>,
          upsert: true,
        );
        if (result.hasWriteErrors) {
          throw GrpcError.internal(
              'hasWriteErrors ${result.writeError!.errmsg}');
        }
        if (result.ok != 1) {
          throw GrpcError.unknown(
              'update != 1 ${result.document} ${result.serverResponses}');
        }
        log.logRpcExit('updateDevicePassword',
            resultData: {'chainId': request.chainId});
        return StatusResponse()
          ..type = StatusResponse_Type.UPDATED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        log.logRpcError('updateDevicePassword', e);
        rethrow;
      }
    });
  }

  @override
  Future<StatusResponse> deleteOneUser(
      ServiceCall? call, UserId request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('deleteOneUser', requestData: {'userId': request.userId});
    if (request.userId.isEmpty) {
      throw GrpcError.invalidArgument('user oid cannot be empty');
    }
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    if (userPermission.userManagementRights.rights
            .any((e) => e == Right.delete) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to delete users');
    }

    if (userPermission.userId == request.userId) {
      throw GrpcError.permissionDenied('user cannot delete themselves');
    }

    final userPrivate = await _checkUserAndProtoIt(request.userId);
    if (userPrivate.firmId != userPermission.firmId) {
      throw GrpcError.permissionDenied('user belongs to a different firm');
    }

    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        // ignore: unused_local_variable
        final result =
            await userCollection.deleteOne(where.eq('userId', request.userId));
        log.logRpcExit('deleteOneUser', resultData: {'userId': request.userId});
        return StatusResponse()
          ..type = StatusResponse_Type.DELETED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        log.logRpcError('deleteOneUser', e);
        rethrow;
      }
    });
  }

  ///
  ///
  /// boutique, device, chain, firm
  ///
  ///

  /// Inserts a new firm. [firm.firmId] is the next counter value as a string.
  /// A duplicate firm id allocates again. A duplicate referral code keeps the
  /// same firm id and tries another code. A burned counter value is acceptable.
  Future<({String firmId, Firm firm, bool inserted})> _insertAllocatedFirm(
    Db db, {
    required String name,
    required String currencyCode,
    required Timestamp creationDateUTC,
  }) async {
    final firmCollection = db.collection(firmCollectionName);
    Object? lastDuplicate;

    for (var attempt = 0; attempt < firmIdInsertAttempts; attempt++) {
      final firmId = await firmIds.nextFirmId(db);
      for (var codeAttempt = 0;
          codeAttempt < firmIdInsertAttempts;
          codeAttempt++) {
        final referralCode = firmIds.nextReferralCode();
        final firm = Firm(
          firmId: firmId,
          name: name,
          status: true,
          creationDateUTC: creationDateUTC,
          referralCode: referralCode,
        )..currency = currencyCode;
        final document = firm.toProto3Json() as Map<String, dynamic>;

        try {
          final result = await firmCollection.insertOne(document);
          final token = duplicateKeyIndexToken(result);
          if (token == 'firmId') {
            lastDuplicate = result.writeError?.errmsg;
            break;
          }
          if (token == 'referralCode') {
            lastDuplicate = result.writeError?.errmsg;
            continue;
          }
          if (result.hasWriteErrors) {
            throw GrpcError.unknown(
                'hasWriteErrors ${result.writeError!.errmsg}');
          }
          final inserted = result.success && result.document != null;
          return (firmId: firmId, firm: firm, inserted: inserted);
        } catch (e) {
          if (e is GrpcError) rethrow;
          final token = duplicateKeyIndexTokenFromMessage(e.toString());
          if (token == 'firmId') {
            lastDuplicate = e;
            break;
          }
          if (token == 'referralCode') {
            lastDuplicate = e;
            continue;
          }
          rethrow;
        }
      }
    }

    throw GrpcError.unknown('could not allocate a firmId: $lastDuplicate');
  }


  /// only one firm per 'company' using weebi
  /// 1. user signup and get a userId
  /// 2. either
  ///     - A. user create a firm
  ///     - B. user joins a firm
  /// New firms receive the next whole number from the counters collection, stored as a string.
  /// Existing epoch firm ids are left unchanged.
  /// Chain and Boutique will be created by default and will use the same firmId
  /// createFirm binds the user to the firm and returns the credential for that firm. The caller installs it and does not sign in again.
  @override
  Future<CreateFirmResponse> createFirm(
      ServiceCall? call, CreateFirmRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('createFirm', requestData: {'name': request.name});
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    if (userPermission.firmRights.rights.any((e) => e == Right.create) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to create firm');
    }

    if (userPermission.firmId.isNotEmpty) {
      throw GrpcError.permissionDenied(
          'userPermissions already contain firmId');
    }
    // ? should we check that no other firm exist for this accouunt ?
    // set the appropriate ids

    final nowProtoUTC = DateTime.now().toUtc().timestampProto;
    final platformCurrency = AppEnvironment.platformDefaultCurrency;
    final defaultCurrencyCode =
        request.hasCurrency() && request.currency.trim().isNotEmpty
            ? CurrencyResolution.normalizeOr(request.currency, platformCurrency)
            : platformCurrency;

    return databaseMiddleware<CreateFirmResponse>(_poolService, (db) async {
      try {
        final created = await _insertAllocatedFirm(
          db,
          name: request.name,
          currencyCode: defaultCurrencyCode,
          creationDateUTC: nowProtoUTC,
        );
        final firmId = created.firmId;
        final firm = created.firm;
        if (created.inserted) {
          final permissions = UserPermissions.create()
            ..articleRights = RightsAdmin.article
            ..boutiqueRights = RightsAdmin.boutique
            ..contactRights = RightsAdmin.contact
            ..chainRights = RightsAdmin.chain
            ..firmRights = RightsAdmin.firm
            ..ticketRights = RightsAdmin.ticket
            ..boolRights = RightsAdmin.boolRights
            ..userManagementRights = RightsAdmin.userManagement
            ..billingRights = RightsAdmin.billing
            ..firmId = firmId
            ..userId = userPermission.userId
            ..isFirmCreator = true
            ..fullAccess = AccessFull(hasFullAccess: true);

          try {
            await _updateUserFirmIdAndPermissionsDBExec(
                userPermission.userId, firmId, permissions);
          } on GrpcError catch (e) {
            log.logRpcError('createFirm', e,
                extra: {'step': '_updateUserFirmIdAndPermissionsDBExec'});
            rethrow;
          }

          final defaultBoutiquePb = BoutiquePb.create()
            ..boutiqueId = firmId
            ..name = request.name
            ..currency = defaultCurrencyCode;
          if (request.hasBoutiqueMail()) {
            final boutiqueMail = request.boutiqueMail.trim();
            if (boutiqueMail.isNotEmpty) {
              defaultBoutiquePb.mail = boutiqueMail;
            }
          }
          if (request.hasBoutiquePhone()) {
            final phoneDisplay = request.boutiquePhone.trim();
            if (phoneDisplay.isNotEmpty) {
              defaultBoutiquePb.phone =
                  _phoneFromBoutiqueDisplay(phoneDisplay);
            }
          }

          final chain = Chain(
              firmId: firmId,
              chainId: firmId,
              name: request.name,
              creationDateUTC: nowProtoUTC,
              currency: defaultCurrencyCode,
              boutiques: [
                BoutiqueMongo.create()
                  ..firmId = firmId
                  ..chainId = firmId
                  ..boutiqueId = firmId
                  ..name = request.name
                  ..creationTimestampUTC = nowProtoUTC
                  ..boutique = defaultBoutiquePb
              ]);
          if (request.hasCommercialRegisterNumber()) {
            final register = request.commercialRegisterNumber.trim();
            if (register.isNotEmpty) {
              chain.commercialRegisterNumber = register;
              chain.boutiques.first.boutique.commercialRegisterNumber =
                  register;
            }
          }

          try {
            await _createOneChainDBExec(chain, log: log);
          } on GrpcError catch (e) {
            log.logRpcError('createFirm', e,
                extra: {'step': '_createOneChainDBExec'});
            rethrow;
          }

          _notifySignupOpsAsync(
            userId: userPermission.userId,
            firmId: firmId,
            firmName: request.name,
            boutiqueMail: request.hasBoutiqueMail()
                ? request.boutiqueMail.trim()
                : '',
            boutiquePhone: request.hasBoutiquePhone()
                ? request.boutiquePhone.trim()
                : '',
          );

          final minted = _signUserTokens(permissions);
          final existingSessionId = _getSessionIdFromMetadata(call);
          final isWebSession =
              existingSessionId != null && existingSessionId.isNotEmpty;
          if (isWebSession) {
            await _updateWebSession(
              sessionId: existingSessionId,
              accessToken: minted.accessToken,
              refreshToken: minted.refreshToken,
              log: log,
            );
          }

          log.logRpcExit('createFirm', resultData: {'firmId': firmId});

          // Match authenticateWithCredentials(isWebApp: true): when updating a
          // server-side web session, keep JWTs out of the browser response.
          return CreateFirmResponse(
            statusResponse: StatusResponse.create()
              ..type = StatusResponse_Type.CREATED
              ..id = firmId
              ..timestamp = DateTime.now().timestampProto,
            firm: firm,
            accessToken: isWebSession ? '' : minted.accessToken,
            refreshToken: isWebSession ? '' : minted.refreshToken,
            sessionId: isWebSession ? existingSessionId : '',
          );
        } else {
          log.logRpcExit('createFirm', resultData: {
            'error': 'result.ok != 1 || result.document == null',
            'firmId': firmId,
            'name': request.name,
          });

          return CreateFirmResponse(
              statusResponse: StatusResponse.create()
                ..type = StatusResponse_Type.ERROR
                ..message = 'result.ok != 1 || result.document == null'
                ..timestamp = DateTime.now().timestampProto);
        }
      } on GrpcError catch (e) {
        log.logRpcError('createFirm', e);
        rethrow;
      } catch (e, stacktrace) {
        log.logRpcError('createFirm', e, stackTrace: stacktrace);
        rethrow;
      }
    });
  }

  Future<StatusResponse> _updateUserFirmIdAndPermissionsDBExec(
      String userId, String firmId, UserPermissions permissions) async {
    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        final result = await userCollection.updateOne(
          where.eq('userId', userId),
          ModifierBuilder().set('firmId', firmId).set('permissions',
              permissions.toProto3Json() as Map<String, dynamic>),
        );
        if (!result.isSuccess || result.nMatched < 1) {
          throw GrpcError.internal(
              'createFirm did not update user $userId');
        }

        return StatusResponse()
          ..type = StatusResponse_Type.UPDATED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        print('_updateUserFirmIdAndPermissionsDBExec $e');
        rethrow;
      } catch (e, stacktrace) {
        print('_updateUserFirmIdAndPermissionsDBExec $e');
        // the whole stacktrace is heavy
        print(stacktrace);
        rethrow;
      }
    });
  }

  Future<StatusResponse> _updateUserDBExec(UserPublic user) async {
    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        final modifier = ModifierBuilder()
            .set('firstname', user.firstname)
            .set('lastname', user.lastname)
            .set('mail', user.mail)
            .set('phone', user.phone.toProto3Json() as Map<String, dynamic>)
            .set('permissions',
                user.permissions.toProto3Json() as Map<String, dynamic>);
        // Keep top-level firmId in sync with nested permissions.firmId so JWT
        // heal and tenant queries stay consistent after sparse updates.
        if (user.permissions.firmId.isNotEmpty) {
          modifier.set('firmId', user.permissions.firmId);
        }
        await userCollection.update(
          where.eq('userId', user.userId),
          modifier,
        );
        return StatusResponse()
          ..type = StatusResponse_Type.UPDATED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        print(e);
        rethrow;
      } catch (e, stacktrace) {
        // the whole stacktrace is heavy
        print(stacktrace);
        rethrow;
      }
    });
  }

  @override
  Future<Firm> readOneFirm(ServiceCall? call, Empty request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('readOneFirm');
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    if (userPermission.firmRights.rights.any((e) => e == Right.read) == false) {
      throw GrpcError.permissionDenied('user does not have right to read firm');
    }
    return databaseMiddleware<Firm>(_poolService, (db) async {
      final firmCollection = db.collection(firmCollectionName);

      try {
        final firmMongo = await firmCollection
            .findOne(where.eq('firmId', userPermission.firmId));
        if (firmMongo == null) {
          log.warning('Firm not found',
              extra: {'firmId': userPermission.firmId});
          throw GrpcError.notFound(
              'Did not find firmId ${userPermission.firmId}');
        }
        final firm = Firm()
          ..mergeFromProto3Json(firmMongo, ignoreUnknownFields: true);
        log.logRpcExit('readOneFirm');
        return firm;
      } on GrpcError catch (e) {
        log.logRpcError('readOneFirm', e);
        rethrow;
      }
    });
  }

  /// Sets [UserPermissions.hasClosedYears] when any boutique of the firm
  /// has soft-closed calendar years (JWT claim for ticket_service gate).
  Future<void> _applyHasClosedYearsClaim(UserPermissions permissions) async {
    if (permissions.firmId.isEmpty) return;
    final chainsMongo = await _readChainsMongoFromDb(permissions.firmId);
    final chains = <Chain>[
      for (final m in chainsMongo)
        Chain.create()..mergeFromProto3Json(m, ignoreUnknownFields: true),
    ];
    if (firmHasClosedYears(chains)) {
      permissions.hasClosedYears = true;
    }
  }

  /// Reads chain documents from DB. No filtering.
  Future<List<Map<String, dynamic>>> _readChainsMongoFromDb(
      String firmId) async {
    return databaseMiddleware<List<Map<String, dynamic>>>(_poolService,
        (db) async {
      final boutiqueCollection = db.collection(boutiqueCollectionName);
      print('DEBUG: _readChainsMongoFromDb fetching for firmId: $firmId');
      final chainsMongo = await boutiqueCollection
          .find(where.eq('firmId', firmId).limit(100))
          .toList();
      print('DEBUG: _readChainsMongoFromDb fetched ${chainsMongo.length} chains');

      // We manually strip logos to avoid huge payloads and BsonBinary parsing issues
      // which are known to cause 502/CORS errors in gRPC-web
      for (final chain in chainsMongo) {
        if (chain.containsKey('boutiques') && chain['boutiques'] is List) {
          for (final boutique in chain['boutiques']) {
            if (boutique is Map) {
              boutique.remove('logo');
            }
          }
        }
      }
      return chainsMongo.cast<Map<String, dynamic>>();
    });
  }

  /// Single place for protoing chains. [filterActiveBoutiques] and [filterActiveChains]
  /// control whether soft-deleted boutiques/chains are excluded.
  List<Chain> _chainsMongoToChainsProto(
    List<Map<String, dynamic>> chainsMongo, {
    bool filterActiveBoutiques = false,
    bool filterActiveChains = false,
  }) {
    if (chainsMongo.isEmpty) {
      return [];
    }
    final chains = <Chain>[];
    for (final chainMongo in chainsMongo) {
      try {
        final chainTemp = Chain.create()
          ..mergeFromProto3Json(chainMongo, ignoreUnknownFields: true);

        if (filterActiveChains && chainTemp.isDeleted) continue;

        final boutiques = filterActiveBoutiques
            ? chainTemp.boutiques.where((b) => !b.isDeleted).toList()
            : chainTemp.boutiques;

        final chain = Chain.create()
          ..chainId = chainTemp.chainId
          ..firmId = chainTemp.firmId
          ..name = chainTemp.name
          ..lastUpdateTimestampUTC = chainTemp.lastUpdateTimestampUTC
          ..lastUpdatedByuserId = chainTemp.lastUpdatedByuserId
          ..creationDateUTC = chainTemp.creationDateUTC
          ..boutiques.addAll(boutiques)
          ..isDeleted = chainTemp.isDeleted
          ..deletedBy = chainTemp.deletedBy
          ..restoredBy = chainTemp.restoredBy;
        if (chainTemp.hasCurrency()) {
          chain.currency = chainTemp.currency;
        }
        if (chainTemp.hasIsDualCurrencyEnabled()) {
          chain.isDualCurrencyEnabled = chainTemp.isDualCurrencyEnabled;
        }
        if (chainTemp.hasSecondaryDisplayCurrency()) {
          chain.secondaryDisplayCurrency = chainTemp.secondaryDisplayCurrency;
        }
        if (chainTemp.hasBusinessRules()) {
          chain.businessRules = chainTemp.businessRules;
        }
        if (chainTemp.hasCommercialRegisterNumber()) {
          chain.commercialRegisterNumber = chainTemp.commercialRegisterNumber;
        }
        if (chainTemp.hasCommerceType()) {
          chain.commerceType = chainTemp.commerceType;
        }
        if (chainTemp.hasIsicCode()) {
          chain.isicCode = chainTemp.isicCode;
        }
        if (chainTemp.hasIsicSubCode()) {
          chain.isicSubCode = chainTemp.isicSubCode;
        }

        chains.add(chain);
      } catch (e, stackTrace) {
        print('DEBUG: _chainsMongoToChainsProto failed for chain ${chainMongo['chainId']}: $e');
        _logger.error('Failed to parse chain document from MongoDB',
            extra: {'chainId': chainMongo['chainId']},
            error: e,
            stackTrace: stackTrace);
        // Continue to next chain instead of failing the whole request
      }
    }
    return chains;
  }

  /// Returns all chains with all boutiques (no filtering).
  Future<List<Chain>> _readAllChainsAndProtoThem(
      UserPermissions userPermissions) async {
    final chainsMongo = await _readChainsMongoFromDb(userPermissions.firmId);
    return _chainsMongoToChainsProto(chainsMongo,
        filterActiveBoutiques: false, filterActiveChains: false);
  }

  /// Returns only active chains and active boutiques (filters out soft-deleted).
  Future<List<Chain>> _readActiveChainsAndActiveBoutiquesAndProtoThem(
      UserPermissions userPermissions) async {
    final chainsMongo = await _readChainsMongoFromDb(userPermissions.firmId);
    return _chainsMongoToChainsProto(chainsMongo,
        filterActiveBoutiques: true, filterActiveChains: true);
  }

  List<Chain> _filterChainsByAccess(
      UserPermissions userPermissions, List<Chain> chains) {
    if (userPermissions.fullAccess.hasFullAccess) {
      return chains;
    }
    final allowedChainIds = userPermissions.limitedAccess.chainIds.ids.toSet();
    return chains
        .where((chain) => allowedChainIds.contains(chain.chainId))
        .toList();
  }

  /// if no match whith firmId and chainId throws GrpcError.notFound
  Future<Chain> _checkOneChainAndProtoIt(String firmId, String chainId) async {
    return databaseMiddleware<Chain>(_poolService, (db) async {
      final boutiqueCollection = db.collection(boutiqueCollectionName);

      try {
        final chainMongo = await boutiqueCollection
            .findOne(where.eq('firmId', firmId).eq('chainId', chainId));
        if (chainMongo == null) {
          throw GrpcError.notFound(
              'firm/chain not found firmId: $firmId chainId:$chainId');
        }
        // Recursively sanitize to remove any remaining _id or binary data
        _sanitizeMongoDoc(chainMongo);
        return Chain.create()
          ..mergeFromProto3Json(chainMongo, ignoreUnknownFields: true);
      } on GrpcError catch (e) {
        print('_checkOneChainAndProtoIt $e');
        rethrow;
      }
    });
  }

  Future<Firm> _readFirmFromDb(String firmId) async {
    if (firmId.isEmpty) return Firm();
    return databaseMiddleware<Firm>(_poolService, (db) async {
      final doc = await db
          .collection(firmCollectionName)
          .findOne(where.eq('firmId', firmId));
      if (doc == null) return Firm();
      return Firm()
        ..mergeFromProto3Json(
          Map<String, dynamic>.from(doc),
          ignoreUnknownFields: true,
        );
    });
  }

  // Future<List<String>> _readAllBoutiquesInChain(UserPrivate user) async {
  //   final chains = await _readActiveChainsAndActiveBoutiquesAndProtoThem(user.permissions);
  //   final boutiques = <Boutique>[];
  //   for (final requestchainId in user.permissions.limitedAccess.chainIds.ids) {
  //     for (final chain in chains) {
  //       if (requestchainId == chain.chainId) {
  //         for (final boutique in chain.boutiques) {
  //           if (boutique.firmId == user.firmId &&
  //               boutique.chainId == requestchainId) {
  //             boutiques.add(boutique);
  //           }
  //         }
  //       }
  //     }
  //   }
  //   return boutiques.map((e) => e.boutiqueId).toList();
  // }

  @override
  Future<StatusResponse> createOneBoutique(
      ServiceCall? call, BoutiqueRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('createOneBoutique', requestData: {
      'chainId': request.chainId,
      'name': request.boutique.name
    });
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    if (userPermission.boutiqueRights.rights.any((e) => e == Right.create) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to create boutique');
    }
    if (userPermission.isFirmAndChainAccessible(
            userPermission.firmId, request.chainId) ==
        false) {
      throw GrpcError.permissionDenied(
          'user cannot create data for firm ${userPermission.firmId} or chain ${request.chainId}');
    }

    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);

    final firm = await _readFirmFromDb(userPermission.firmId);
    final platformCurrency = AppEnvironment.platformDefaultCurrency;

    final nowProtoUTC = DateTime.now().toUtc().timestampProto;
    final boutiqueId = DateTime.now().objectIdString;
    final boutiqueRequest = request.boutique..boutiqueId = boutiqueId;
    if (!boutiqueRequest.hasCurrency() ||
        boutiqueRequest.currency.trim().isEmpty) {
      boutiqueRequest.currency = CurrencyResolution.effectiveForBoutique(
        boutique: boutiqueRequest,
        chain: chain,
        firm: firm,
        platformDefault: platformCurrency,
      );
    } else {
      boutiqueRequest.currency = CurrencyResolution.normalizeOr(
          boutiqueRequest.currency, platformCurrency);
    }

    final boutiqueMongo = BoutiqueMongo.create()
      ..firmId = userPermission.firmId
      ..chainId = request.chainId
      ..boutiqueId = boutiqueId
      ..name = request.boutique.name
      ..creationTimestampUTC = nowProtoUTC
      ..boutique = boutiqueRequest
      ..logo = request.logo
      ..logoExtension = request.logoExtension;

    if (boutiqueRequest.hasBusinessRules()) {
      await _assertBusinessRulesLicenseEntitlement(
        userPermission,
        rules: boutiqueRequest.businessRules,
      );
    }

    chain.boutiques.add(boutiqueMongo);

    final result = await _updateOneChainDBExec(chain, log: log);

    if (result.type == StatusResponse_Type.UPDATED) {
      log.logRpcExit('createOneBoutique',
          resultData: {'boutiqueId': boutiqueId, 'chainId': request.chainId});
      return StatusResponse.create()
        ..type = StatusResponse_Type.CREATED
        ..timestamp = DateTime.now().timestampProto;
    } else {
      log.logRpcError('createOneBoutique',
          GrpcError.unknown('createOneBoutique chainUpdate error $result'));
      throw GrpcError.unknown('createOneBoutique chainUpdate error $result');
    }
  }

  @override
  Future<StatusResponse> createOneChain(
      ServiceCall? call, Chain request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('createOneChain', requestData: {'firmId': request.firmId});

    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    // check permissions
    if (userPermission.chainRights.rights.any((e) => e == Right.create) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to create chain');
    }

    if (request.firmId.isEmpty) {
      request.firmId = userPermission.firmId;
    } else if (request.firmId != userPermission.firmId) {
      throw GrpcError.permissionDenied(
          'user cannot create chain for firm ${request.firmId}');
    }

    final chainId = DateTime.now().objectIdString;
    request.chainId = chainId;
    if (request.boutiques.length > 1) {
      throw GrpcError.invalidArgument('create chain with 1 boutique only');
    }

    final firm = await _readFirmFromDb(request.firmId);
    final platformCurrency = AppEnvironment.platformDefaultCurrency;
    final firmDefault =
        CurrencyResolution.firmDefaultOrPlatform(firm, platformCurrency);
    if (!request.hasCurrency() || request.currency.trim().isEmpty) {
      request.currency = firmDefault;
    } else {
      request.currency =
          CurrencyResolution.normalizeOr(request.currency, firmDefault);
    }
    if (request.boutiques.isNotEmpty) {
      final firstBoutique = request.boutiques.first
        ..firmId = request.firmId
        ..chainId = chainId
        ..boutiqueId = chainId;
      firstBoutique.ensureBoutique();
      final inner = firstBoutique.boutique;
      if (!inner.hasCurrency() || inner.currency.trim().isEmpty) {
        inner.currency = request.currency;
      } else {
        inner.currency =
            CurrencyResolution.normalizeOr(inner.currency, firmDefault);
      }
    }

    if (request.hasBusinessRules()) {
      await _assertBusinessRulesLicenseEntitlement(
        userPermission,
        rules: request.businessRules,
      );
    }
    for (final boutiqueMongo in request.boutiques) {
      if (boutiqueMongo.boutique.hasBusinessRules()) {
        await _assertBusinessRulesLicenseEntitlement(
          userPermission,
          rules: boutiqueMongo.boutique.businessRules,
        );
      }
    }

    final result = await _createOneChainDBExec(request, log: log);
    if (result.type == StatusResponse_Type.CREATED) {
      log.logRpcExit('createOneChain',
          resultData: {'chainId': chainId, 'firmId': request.firmId});
    }
    return result;
  }

  Future<StatusResponse> _createOneChainDBExec(Chain chain,
      {WeebiLoggerWithContext? log}) async {
    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final boutiqueCollection = db.collection(boutiqueCollectionName);

      try {
        final result = await boutiqueCollection
            .insertOne(chain.toProto3Json() as Map<String, dynamic>);
        if (result.hasWriteErrors) {
          throw GrpcError.unknown(
              'hasWriteErrors ${result.writeError!.errmsg}');
        }
        if (result.success && result.document != null) {
          final chainId = result.document!['chainId'];
          return StatusResponse.create()
            ..type = StatusResponse_Type.CREATED
            ..id = chainId
            ..timestamp = DateTime.now().timestampProto;
        } else {
          return StatusResponse.create()
            ..type = StatusResponse_Type.ERROR
            ..message = 'result.ok != 1 || result.document == null'
            ..timestamp = DateTime.now().timestampProto;
        }
      } on GrpcError catch (e) {
        if (log != null) {
          log.logRpcError('_createOneChainDBExec', e);
        } else {
          _logger.logRpcError('_createOneChainDBExec', null, e);
        }
        rethrow;
      } catch (e, stacktrace) {
        if (log != null) {
          log.logRpcError('_createOneChainDBExec', e, stackTrace: stacktrace);
        } else {
          _logger.logRpcError('_createOneChainDBExec', null, e,
              stackTrace: stacktrace);
        }
        rethrow;
      }
    });
  }

  @override
  Future<StatusResponse> updateOneBoutique(
      ServiceCall? call, BoutiqueRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('updateOneBoutique', requestData: {
      'boutiqueId': request.boutique.boutiqueId,
      'chainId': request.chainId
    });
    if (request.boutique.boutiqueId.isEmpty) {
      throw GrpcError.invalidArgument('boutiqueId cannot be empty');
    }
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    if (userPermission.boutiqueRights.rights.any((e) => e == Right.update) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to update boutique');
    }
    if (userPermission.isFirmAndChainAccessible(
            userPermission.firmId, request.chainId) ==
        false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from firm ${userPermission.firmId} or chain ${request.chainId}');
    }

    if (request.boutique.boutiqueId.isEmpty) {
      throw GrpcError.invalidArgument('boutique.boutiqueId cannot be empty');
    }

    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);
    final boutiqueIndex = chain.boutiques
        .indexWhere((e) => e.boutiqueId == request.boutique.boutiqueId);
    if (boutiqueIndex == -1) {
      throw GrpcError.notFound(
          'boutique ${request.boutique.boutiqueId} not found');
    }

    final boutique = chain.boutiques[boutiqueIndex];

    // Prevent updating deleted boutiques
    if (boutique.isDeleted) {
      throw GrpcError.failedPrecondition(
          'cannot update deleted boutique ${request.boutique.boutiqueId}');
    }

    if (request.boutique.hasBusinessRules()) {
      await _assertBusinessRulesLicenseEntitlement(
        userPermission,
        rules: request.boutique.businessRules,
      );
    }

    boutique.boutique = request.boutique;
    boutique.name = request.boutique
        .name; // Sync the outer name field with the nested boutique name
    boutique.isDeleted = request.boutique
        .isDeleted; // Sync the outer isDeleted field with the nested boutique isDeleted
    boutique.deletedBy = request.boutique.deletedBy; // Sync the deletedBy field
    boutique.restoredBy =
        request.boutique.restoredBy; // Sync the restoredBy field
    boutique.logo = request.logo;
    boutique.logoExtension = request.logoExtension;
    boutique.lastTouchTimestampUTC = DateTime.now().timestampProto;

    final result = await _updateOneChainDBExec(chain, log: log);
    log.logRpcExit('updateOneBoutique',
        resultData: {'boutiqueId': request.boutique.boutiqueId});
    return result;
  }

  @override
  Future<StatusResponse> updateOneChain(
      ServiceCall? call, ChainRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('updateOneChain', requestData: {
      'chainId': request.chainId,
      'name': request.name,
      if (request.hasCurrency()) 'currency': request.currency,
      if (request.hasIsDualCurrencyEnabled())
        'isDualCurrencyEnabled': request.isDualCurrencyEnabled,
      if (request.hasSecondaryDisplayCurrency())
        'secondaryDisplayCurrency': request.secondaryDisplayCurrency,
      if (request.hasCommercialRegisterNumber())
        'commercialRegisterNumber': request.commercialRegisterNumber,
      if (request.hasCommerceType()) 'commerceType': request.commerceType.name,
      if (request.hasIsicCode()) 'isicCode': request.isicCode,
      if (request.hasIsicSubCode()) 'isicSubCode': request.isicSubCode,
    });
/*     if (request.boutiques.any((b) => b.firmId != request.firmId)) {
      throw GrpcError.invalidArgument(
          'each boutique.firmId must match the chain.firmId');
    }
    if (request.boutiques.any((b) => b.chainId != request.chainId)) {
      throw GrpcError.invalidArgument(
          'each boutique.chainId must match the chainId');
    } */

    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    if (request.chainId.isEmpty) {
      throw GrpcError.invalidArgument('chain id cannot be empty');
    }
    if (userPermission.chainRights.rights.any((e) => e == Right.update) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to update chain');
    }
    if (userPermission.isFirmAndChainAccessible(
            userPermission.firmId, request.chainId) ==
        false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from firm ${userPermission.firmId} or chain ${request.chainId}');
    }

    if (request.hasBusinessRules()) {
      await _assertBusinessRulesLicenseEntitlement(
        userPermission,
        rules: request.businessRules,
      );
    }

    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final boutiqueCollection = db.collection(boutiqueCollectionName);
      try {
        final needsFirmForCurrency =
            request.hasCurrency() || request.hasSecondaryDisplayCurrency();
        final Firm? firmForCurrency = needsFirmForCurrency
            ? await _readFirmFromDb(userPermission.firmId)
            : null;
        final platformCurrency = AppEnvironment.platformDefaultCurrency;

        var modifier = ModifierBuilder()
            .set('name', request.name)
            .set('lastUpdatedByuserId', userPermission.userId)
            .set(
              'lastUpdateTimestampUTC',
              DateTime.now().toUtc().timestampProto.toProto3Json(),
            );

        if (firmForCurrency != null) {
          final firmDefault = CurrencyResolution.firmDefaultOrPlatform(
              firmForCurrency, platformCurrency);
          if (request.hasCurrency()) {
            final trimmed = request.currency.trim();
            if (trimmed.isEmpty) {
              modifier = modifier.unset('currency');
            } else {
              modifier = modifier.set(
                'currency',
                CurrencyResolution.normalizeOr(trimmed, firmDefault),
              );
            }
          }
          if (request.hasSecondaryDisplayCurrency()) {
            final s = request.secondaryDisplayCurrency.trim();
            if (s.isEmpty) {
              modifier = modifier.unset('secondaryDisplayCurrency');
            } else {
              modifier = modifier.set(
                'secondaryDisplayCurrency',
                CurrencyResolution.normalizeOr(s, firmDefault),
              );
            }
          }
        }

        if (request.hasIsDualCurrencyEnabled()) {
          modifier = modifier.set(
              'isDualCurrencyEnabled', request.isDualCurrencyEnabled);
        }

        if (request.hasBusinessRules()) {
          modifier = modifier.set(
            'businessRules',
            request.businessRules.toProto3Json(),
          );
        }

        if (request.hasCommercialRegisterNumber()) {
          final register = request.commercialRegisterNumber.trim();
          if (register.isEmpty) {
            modifier = modifier.unset('commercialRegisterNumber');
          } else {
            modifier = modifier.set('commercialRegisterNumber', register);
          }
        }

        if (request.hasCommerceType()) {
          if (request.commerceType == CommerceTypePb.unknown) {
            modifier = modifier.unset('commerceType');
          } else {
            modifier = modifier.set('commerceType', request.commerceType.name);
          }
        }

        if (request.hasIsicCode()) {
          final isic = request.isicCode.trim();
          if (isic.isEmpty) {
            modifier = modifier.unset('isicCode');
          } else {
            modifier = modifier.set('isicCode', isic);
          }
        }

        if (request.hasIsicSubCode()) {
          final sub = request.isicSubCode.trim();
          if (sub.isEmpty) {
            modifier = modifier.unset('isicSubCode');
          } else {
            modifier = modifier.set('isicSubCode', sub);
          }
        }

        final result = await boutiqueCollection.updateOne(
          where
              .eq('firmId', userPermission.firmId)
              .eq('chainId', request.chainId),
          modifier,
        );
        if (result.hasWriteErrors) {
          throw GrpcError.unknown(
              'hasWriteErrors ${result.writeError!.errmsg}');
        }
        if (result.nMatched == 0) {
          throw GrpcError.notFound('chain ${request.chainId} not found');
        }
        log.logRpcExit('updateOneChain',
            resultData: {'chainId': request.chainId});
        return StatusResponse()
          ..type = StatusResponse_Type.UPDATED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        log.logRpcError('updateOneChain', e);
        rethrow;
      } catch (e, stacktrace) {
        log.error('updateOneChain unexpected error',
            error: e, stackTrace: stacktrace);
        rethrow;
      }
    });
  }

  /// Licence gate for chain/boutique [BusinessRules] (no firm-creator joker).
  Future<void> _assertBusinessRulesLicenseEntitlement(
    UserPermissions userPermissions, {
    required BusinessRules rules,
  }) async {
    if (!businessRulesRequireLicensedSeat(rules)) return;

    await databaseMiddleware<void>(_poolService, (db) async {
      await assertUserMayPersistBusinessRulesWithDb(
        db,
        userPermissions: userPermissions,
        rules: rules,
      );
    });
  }

  Future<StatusResponse> _updateOneChainDBExec(Chain chain,
      {WeebiLoggerWithContext? log}) async {
    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final boutiqueCollection = db.collection(boutiqueCollectionName);

      try {
        final result = await boutiqueCollection.replaceOne(
          where.eq('firmId', chain.firmId).eq('chainId', chain.chainId),
          chain.toProto3Json() as Map<String, dynamic>,
          upsert: true,
        );
        if (result.hasWriteErrors) {
          throw GrpcError.internal(
              'hasWriteErrors ${result.writeError!.errmsg}');
        }
        if (result.ok != 1) {
          throw GrpcError.unknown(
              'update != 1 ${result.document} ${result.serverResponses}');
        }
        return StatusResponse()
          ..type = StatusResponse_Type.UPDATED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        if (log != null) {
          log.logRpcError('_updateOneChainDBExec', e);
        } else {
          _logger.logRpcError('_updateOneChainDBExec', null, e);
        }
        rethrow;
      } catch (e, stacktrace) {
        if (log != null) {
          log.logRpcError('_updateOneChainDBExec', e, stackTrace: stacktrace);
        } else {
          _logger.logRpcError('_updateOneChainDBExec', null, e,
              stackTrace: stacktrace);
        }
        rethrow;
      }
    });
  }

  /// chain rights encompass device pairing
  /// right.delete is the right to delete a device
  @override
  Future<StatusResponse> deleteOneDevice(
      ServiceCall? call, DeleteDeviceRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('deleteOneDevice', requestData: {
      'chainId': request.chainId,
      'deviceId': request.device.deviceId
    });
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    if (userPermission.chainRights.rights.any((e) => e == Right.delete) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to delete device');
    }
    if (userPermission.isChainAccessible(request.chainId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from chain ${request.chainId}');
    }

    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);
    // find the device
    final btqIndexDeviceIndex =
        chain.boutiqueIndexAndDeviceIndex(request.device);
    // remove device
    chain.boutiques[btqIndexDeviceIndex.boutiqueIndex].devices
        .removeAt(btqIndexDeviceIndex.deviceIndex);
    // update chain in db

    try {
      await _updateOneChainDBExec(chain, log: log);
      log.logRpcExit('deleteOneDevice',
          resultData: {'chainId': request.chainId});
      return StatusResponse()
        ..type = StatusResponse_Type.DELETED
        ..timestamp = DateTime.now().timestampProto;
    } catch (e) {
      log.logRpcError('deleteOneDevice', e);
      rethrow;
    }
  }

  /// True when [a] was enrolled before [b] (timestamp, then deviceId).
  static bool _deviceEnrolledEarlier(Device a, Device b) {
    final secCmp = a.timestamp.seconds.compareTo(b.timestamp.seconds);
    if (secCmp != 0) return secCmp < 0;
    final nanosCmp = a.timestamp.nanos.compareTo(b.timestamp.nanos);
    if (nanosCmp != 0) return nanosCmp < 0;
    return a.deviceId.compareTo(b.deviceId) < 0;
  }

  @override
  Future<IsADeviceInChainResponse> isADeviceInChain(
      ServiceCall? call, ReadDevicesRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('isADeviceInChain', requestData: {
      'chainId': request.chainId,
      'deviceId': request.deviceId,
    });
    if (request.chainId.isEmpty) {
      throw GrpcError.invalidArgument('chainId cannot be empty');
    }
    final userPermissions = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    final chain =
        await _checkOneChainAndProtoIt(userPermissions.firmId, request.chainId);

    final devices = <Device>[];
    for (final boutique in chain.boutiques) {
      for (final device in boutique.devices) {
        if (device.status) {
          devices.add(device);
        }
      }
    }

    final bool isADevice;
    if (request.deviceId.isEmpty) {
      // Legacy clients: any active device in the chain.
      isADevice = devices.isNotEmpty;
    } else {
      final self =
          devices.where((d) => d.deviceId == request.deviceId).firstOrNull;
      if (self == null) {
        // Unknown id with other devices → pull; empty chain → push.
        isADevice = devices.isNotEmpty;
      } else {
        isADevice = devices.any((d) =>
            d.deviceId != self.deviceId && _deviceEnrolledEarlier(d, self));
      }
    }

    log.logRpcExit('isADeviceInChain', resultData: {'isADevice': isADevice});
    return IsADeviceInChainResponse(isADevice: isADevice);
  }

  @override
  Future<Devices> readDevices(
      ServiceCall? call, ReadDevicesRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('readDevices', requestData: {'chainId': request.chainId});
    if (request.chainId.isEmpty) {
      throw GrpcError.invalidArgument('chainId cannot be empty');
    }
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    if (userPermission.boutiqueRights.rights.any((e) => e == Right.read) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to read boutiques/devices');
    }
    if (userPermission.isChainAccessible(request.chainId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from chain ${request.chainId}');
    }

    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);

    final devices = <Device>[];
    for (final boutique in chain.boutiques) {
      if (userPermission.isBoutiqueAccessible(boutique.boutiqueId)) {
        for (final device in boutique.devices) {
          if (device.chainId == request.chainId &&
              device.boutiqueId == boutique.boutiqueId) {
            devices.add(device);
          }
        }
      }
    }
    log.logRpcExit('readDevices', resultData: {'deviceCount': devices.length});
    return Devices(devices: devices);
  }

  @override
  Future<SignUpResponse> signUp(ServiceCall call, SignUpRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('signUp', requestData: {
      'mail': request.mail,
    });

    final mailAndEncyptedPassword = _checkCredentials(
        Credentials(mail: request.mail, password: request.password));

    final user = await _isMailAlreadyUsed(mailAndEncyptedPassword.mail);
    final phone = _phoneFromSignUp(request);
    if (user.userId.isNotEmpty) {
      if (_isPendingUser(user)) {
        return await _updatePendingUser(
            user, mailAndEncyptedPassword.passwordEncrypted, phone);
      } else {
        // user signed it at least once
        throw GrpcError.invalidArgument(
            'mail ${request.mail} is not available');
      }
    }
    return databaseMiddleware<SignUpResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        // mail/user does not exist AND is not a pending user
        final userId = DateTime.now().objectIdString;
        final permissions = founderPermissions(userId);
        final userPrivate = UserPrivate(
          userId: userId,
          permissions: permissions,
          passwordEncrypted: mailAndEncyptedPassword.passwordEncrypted,
          mail: mailAndEncyptedPassword.mail,
          firstname: request.firstname,
          lastname: request.lastname,
          phone: phone,
          mustChangePassword: false,
          creationDateUTC: DateTime.now().toUtc().timestampProto,
        );

        final result = await userCollection
            .insertOne(userPrivate.toProto3Json() as Map<String, dynamic>);
        if (result.hasWriteErrors) {
          throw GrpcError.unknown(
              'hasWriteErrors ${result.writeError!.errmsg}');
        }
        final timestamp = DateTime.now().timestampProto;
        if (result.success && result.document != null) {
          final userId = result.document!['userId'];

          // Call weebi_express to send confirmation email (fire-and-forget)
          _sendConfirmationEmailAsync(
            userId: userId,
            email: request.mail,
            firstname: request.firstname,
            lastname: request.lastname,
          );

          log.logRpcExit('signUp', resultData: {
            'userId': userId,
            'mail': request.mail,
          });

          return SignUpResponse(
              statusResponse: StatusResponse()
                ..id = userId
                ..type = StatusResponse_Type.CREATED
                ..timestamp = timestamp,
              userId: userId);
        } else {
          return SignUpResponse(
              statusResponse: StatusResponse()
                ..type = StatusResponse_Type.ERROR
                ..timestamp = timestamp);
        }
      } on GrpcError catch (e) {
        log.error('Signup error', extra: {'mail': request.mail}, error: e);
        rethrow;
      }
    });
  }

  /// Phone is optional so older clients can still sign up.
  /// A number without a country code is rejected.
  static Phone _phoneFromSignUp(SignUpRequest request) {
    if (!request.hasPhone()) return Phone();
    final number = request.phone.number.trim();
    if (number.isEmpty) return Phone();
    if (request.phone.countryCode <= 0) {
      throw GrpcError.invalidArgument('phone country code is required');
    }
    if (!RegExp(r'^\d+$').hasMatch(number)) {
      throw GrpcError.invalidArgument('phone number must contain digits only');
    }
    return Phone(countryCode: request.phone.countryCode, number: number);
  }

  /// Parses a boutique phone display string into [Phone].
  /// Accepts forms like "+243 999999" or a bare number.
  static Phone _phoneFromBoutiqueDisplay(String display) {
    final trimmed = display.trim();
    if (trimmed.isEmpty) {
      return Phone.create();
    }
    final match = RegExp(r'^\+(\d+)\s*(.*)$').firstMatch(trimmed);
    if (match != null) {
      final countryCode = int.tryParse(match.group(1) ?? '') ?? 0;
      final number =
          (match.group(2) ?? '').replaceAll(RegExp(r'\s+'), '').trim();
      if (countryCode > 0 && number.isNotEmpty) {
        return Phone(countryCode: countryCode, number: number);
      }
    }
    return Phone(countryCode: 0, number: trimmed);
  }

  /// Notifies weebi_express to email ops about a new firm (fire-and-forget).
  void _notifySignupOpsAsync({
    required String userId,
    required String firmId,
    required String firmName,
    required String boutiqueMail,
    required String boutiquePhone,
  }) {
    final baseUrl = AppEnvironment.weebiExpressBaseUrl;
    if (baseUrl == null || baseUrl.isEmpty) {
      _logger.warning(
          'WEEBI_EXPRESS_BASE_URL not configured, skipping signup ops email',
          extra: {'userId': userId, 'firmId': firmId});
      return;
    }

    () async {
      String accountEmail = '';
      String firstname = '';
      String lastname = '';
      var phoneForOps = boutiquePhone.trim();
      try {
        final user = await _checkUserAndProtoIt(userId);
        accountEmail = user.mail.trim();
        firstname = user.firstname.trim();
        lastname = user.lastname.trim();
        if (phoneForOps.isEmpty) {
          final number = user.phone.number.trim();
          if (number.isNotEmpty && user.phone.countryCode > 0) {
            phoneForOps = '+${user.phone.countryCode} $number';
          }
        }
      } catch (e) {
        _logger.warning('Could not load user for signup ops email',
            extra: {'userId': userId, 'firmId': firmId, 'error': '$e'});
      }

      final expressSecret = AppEnvironment.weebiExpressJwtSecretKey;
      final jwt = JsonWebToken(secretKeyFactory: () => expressSecret);
      jwt.createPayload(
        'weebi_express_service_account',
        expireIn: const Duration(hours: 1),
      );
      final token = jwt.sign();

      final payload = jsonEncode({
        'userId': userId,
        'firmId': firmId,
        'firmName': firmName,
        'email': accountEmail,
        'firstname': firstname,
        'lastname': lastname,
        'boutiqueMail': boutiqueMail,
        'boutiquePhone': phoneForOps,
      });

      final url = Uri.parse('$baseUrl/api/v1/emails/notify-signup');
      try {
        final response = await http.post(
          url,
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $token',
          },
          body: payload,
        );
        if (response.statusCode == 200) {
          _logger.info('Signup ops email requested',
              extra: {'userId': userId, 'firmId': firmId});
        } else {
          _logger.warning('Failed to request signup ops email', extra: {
            'userId': userId,
            'firmId': firmId,
            'statusCode': response.statusCode,
            'response': response.body,
          });
        }
      } catch (error) {
        _logger.error('Error calling weebi_express notify-signup',
            extra: {'userId': userId, 'firmId': firmId}, error: error);
      }
    }();
  }

  /// Sends confirmation email via weebi_express service (async, non-blocking)
  /// This is fire-and-forget - errors are logged but don't affect the signup flow
  void _sendConfirmationEmailAsync({
    required String userId,
    required String email,
    required String firstname,
    required String lastname,
  }) {
    final baseUrl = AppEnvironment.weebiExpressBaseUrl;
    if (baseUrl == null || baseUrl.isEmpty) {
      _logger.warning(
          'WEEBI_EXPRESS_BASE_URL not configured, skipping confirmation email',
          extra: {'userId': userId, 'email': email});
      return;
    }

    // Create service account JWT token with weebi_express secret
    final expressSecret = AppEnvironment.weebiExpressJwtSecretKey;
    final jwt = JsonWebToken(secretKeyFactory: () => expressSecret);
    jwt.createPayload(
      'weebi_express_service_account',
      expireIn: const Duration(hours: 1),
    );
    final token = jwt.sign();

    // Prepare request payload
    final payload = jsonEncode({
      'userId': userId,
      'email': email,
      'firstname': firstname,
      'lastname': lastname,
    });

    // Make async HTTP request (fire-and-forget)
    final url = Uri.parse('$baseUrl/api/v1/emails/send-confirmation');
    http
        .post(
      url,
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      },
      body: payload,
    )
        .then((response) {
      if (response.statusCode == 200) {
        _logger.info('Confirmation email sent successfully',
            extra: {'userId': userId, 'email': email});
      } else {
        _logger.warning('Failed to send confirmation email', extra: {
          'userId': userId,
          'email': email,
          'statusCode': response.statusCode,
          'response': response.body,
        });
      }
    }).catchError((error) {
      _logger.error('Error calling weebi_express send-confirmation',
          extra: {'userId': userId, 'email': email}, error: error);
    });
  }

  /// returns empty user if not found
  Future<UserPublic> _isMailAlreadyUsed(String mail) async {
    return databaseMiddleware<UserPublic>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);
      try {
        final userMap = await userCollection.findOne(_selectByMail(mail));
        if (userMap != null) {
          return UserPublic.create()
            ..mergeFromProto3Json(userMap, ignoreUnknownFields: true);
        } else {
          return UserPublic.create();
        }
      } catch (e) {
        _logger.error('Error checking if mail already used',
            extra: {'mail': mail}, error: e);
        rethrow;
      }
    });
  }

  /// User created by a firm manager are pending until they sign in
  /// lastSignIn is updated in all auth calls
  bool _isPendingUser(UserPublic user) =>
      user.lastSignIn.seconds == 0 && user.permissions.firmId.isNotEmpty;

  // user was created by someone at ${user.permissions.firmId}
  // so when user signs up we only update password
  // if user was created by mistake, he/she can quit/delete profile to start fresh signup
  Future<SignUpResponse> _updatePendingUser(
      UserPublic user, String passwordEncrypted, Phone phone) async {
    return databaseMiddleware<SignUpResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        final modifier = ModifierBuilder()
            .set('password', passwordEncrypted)
            .set('mustChangePassword', false);
        if (phone.number.isNotEmpty && phone.countryCode > 0) {
          modifier.set(
              'phone', phone.toProto3Json() as Map<String, dynamic>);
        }
        await userCollection.update(where.eq('userId', user.userId), modifier,
            upsert: true);
        return SignUpResponse(
            statusResponse: StatusResponse()
              ..message =
                  'pendingUser from firm ${user.permissions.firmId}, just log in to access it'
              ..type = StatusResponse_Type.UPDATED
              ..timestamp = DateTime.now().timestampProto,
            userId: user.userId);
      } catch (e) {
        _logger.error('Error updating pending user',
            extra: {'userId': user.userId}, error: e);
        rethrow;
      }
    });
  }

  /// Returns all chains including soft-deleted chains and boutiques.
  /// Use for chain management UI (restore, audit). Contrast with
  /// [readAllBoutiques] which filters out soft-deleted.
  @override
  Future<ReadAllChainsResponse> readAllChains(
      ServiceCall? call, Empty request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('readAllChains');
    print('DEBUG: readAllChains entry');
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    _assertIsServiceAccountOrHasFirm(call, userPermission);

    if (userPermission.chainRights.rights.any((e) => e == Right.read) ==
        false) {
      print('DEBUG: readAllChains permission denied');
      throw GrpcError.permissionDenied(
          'user does not have right to read chain');
    }

    try {
      final chains = _filterChainsByAccess(
        userPermission,
        await _readAllChainsAndProtoThem(userPermission),
      );
      print('DEBUG: readAllChains success, count: ${chains.length}');
      log.logRpcExit('readAllChains',
          resultData: {'chainCount': chains.length});
      return ReadAllChainsResponse(chains: chains);
    } on GrpcError catch (e) {
      print('DEBUG: readAllChains GrpcError: ${e.code} ${e.message}');
      log.logRpcError('readAllChains', e);
      rethrow;
    } on MongoDartError catch (e) {
      print('DEBUG: readAllChains MongoDartError: $e');
      log.logRpcError('readAllChains', e,
          extra: {'errorType': 'MongoDartError'});
      rethrow;
    } catch (e, st) {
      print('DEBUG: readAllChains unexpected error: $e');
      log.logRpcError('readAllChains', e, stackTrace: st);
      rethrow;
    }
  }

  /// Returns only active boutiques (excludes soft-deleted chains and boutiques).
  /// Use for selection lists (tickets, devices, etc). Contrast with
  /// [readAllChains] which includes soft-deleted for chain management.
  @override
  Future<ReadAllBoutiquesResponse> readAllBoutiques(
      ServiceCall? call, Empty request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('readAllBoutiques');
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    _assertIsServiceAccountOrHasFirm(call, userPermission);

    if (userPermission.boutiqueRights.rights.any((e) => e == Right.read) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to read boutiques');
    }

    try {
      // Get chains with active boutiques only (as is today)
      final chains = _filterChainsByAccess(
        userPermission,
        await _readActiveChainsAndActiveBoutiquesAndProtoThem(userPermission),
      );
      final allowedBoutiqueIds =
          userPermission.limitedAccess.boutiqueIds.ids.toSet();

      // Extract BoutiquePb from each boutique (following readOneBoutique pattern)
      final allBoutiques = <BoutiquePb>[];
      for (final chain in chains) {
        for (final boutique in chain.boutiques) {
          if (userPermission.fullAccess.hasFullAccess ||
              allowedBoutiqueIds.contains(boutique.boutiqueId)) {
            allBoutiques.add(boutique.boutique);
          }
        }
      }

      log.logRpcExit('readAllBoutiques',
          resultData: {'boutiqueCount': allBoutiques.length});
      return ReadAllBoutiquesResponse(boutiques: allBoutiques);
    } on GrpcError catch (e) {
      log.logRpcError('readAllBoutiques', e);
      rethrow;
    } on MongoDartError catch (e) {
      log.logRpcError('readAllBoutiques', e,
          extra: {'errorType': 'MongoDartError'});
      rethrow;
    } catch (e, st) {
      log.logRpcError('readAllBoutiques', e, stackTrace: st);
      rethrow;
    }
  }

  @override
  Future<StatusResponse> updateUserPassword(
      ServiceCall? call, PasswordUpdateRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('updateUserPassword',
        requestData: {'firmId': request.firmId, 'userId': request.userId});
    if (request.firmId.isEmpty ||
        request.userId.isEmpty ||
        request.passwordNew.isEmpty) {
      throw GrpcError.invalidArgument(
          'firmId / userId / passwordNew cannot be empty');
    }

    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    if (userPermission.isFirmAccessible(request.firmId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from firm ${request.firmId}');
    }

    /// userManagementRights.rights is not enough here
    /// use canUpdateUserPassword
    final isAdminResettingOther = request.userId != userPermission.userId &&
        userPermission.userManagementRights.canUpdateUserPassword;
    if (request.userId != userPermission.userId &&
        isAdminResettingOther == false) {
      throw GrpcError.permissionDenied(
          "you do not have the right to update other users' passwords");
    }

    // Self-service still requires the current password. Admins with
    // canUpdateUserPassword may set another user's password without it.
    if (isAdminResettingOther == false) {
      if (request.passwordCurrent.isEmpty) {
        throw GrpcError.invalidArgument(
            'passwordCurrent cannot be empty when changing your own password');
      }
      if (request.passwordCurrent == request.passwordNew) {
        throw GrpcError.invalidArgument(
            'passwordCurrent and passwordNew must be different');
      }
    }

    final passwordNewEncrypted = _checkAndEncryptPassword(request.passwordNew);
    // we do not use _checkAndEncryptPassword below because it could lead to techical bug (catch 22)
    // in case password making rules change in the future
    final passwordCurrentEncrypted = request.passwordCurrent.isEmpty
        ? ''
        : Encrypter(request.passwordCurrent).encrypted;

    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        /// ****************
        // * double security in case user bearer token is compromised
        /// ****************
        final user = await userCollection.findOne(
            where.eq('firmId', request.firmId).eq('userId', request.userId));
        if (user == null) {
          throw GrpcError.notFound(
              'userId ${request.userId} not found in firmId ${request.firmId}');
        }
        final userMongo = UserPrivate.create()
          ..mergeFromProto3Json(user, ignoreUnknownFields: true);
        if (isAdminResettingOther == false &&
            userMongo.passwordEncrypted != passwordCurrentEncrypted) {
          throw GrpcError.invalidArgument('passwordCurrent is incorrect');
        }

        /// ****************
        // * update password
        /// ****************
        await userCollection.update(
            where.eq('firmId', request.firmId).eq('userId', request.userId),
            ModifierBuilder()
                .set('password', passwordNewEncrypted)
                .set('mustChangePassword', false));

        // Revoke all web sessions for this user
        await _revokeAllUserSessions(request.userId, db);

        log.logRpcExit('updateUserPassword',
            resultData: {'userId': request.userId});
        return StatusResponse()
          ..type = StatusResponse_Type.UPDATED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        log.logRpcError('updateUserPassword', e);
        rethrow;
      } catch (e, stacktrace) {
        log.error('updateUserPassword unexpected error',
            error: e, stackTrace: stacktrace);
        rethrow;
      }
    });
  }

  @override
  Future<UsersPublic> readAllUsers(ServiceCall call, Empty request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('readAllUsers');
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    _assertIsServiceAccountOrHasFirm(call, userPermission);

    if (userPermission.userManagementRights.rights
            .any((e) => e == Right.read) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to read users');
    }
    return databaseMiddleware<UsersPublic>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        final usersMongo = await userCollection
            .find(where.eq('firmId', userPermission.firmId))
            .toList();

        if (usersMongo.isEmpty) {
          log.logRpcExit('readAllUsers', resultData: {'userCount': 0});
          return UsersPublic(users: []);
        }
        final users = <UserPublic>[];
        for (final userMongo in usersMongo) {
          users.add(UserPublic.create()
            ..mergeFromProto3Json(userMongo, ignoreUnknownFields: true));
        }

        if (userPermission.fullAccess.hasFullAccess) {
          log.logRpcExit('readAllUsers',
              resultData: {'userCount': users.length, 'filter': 'fullAccess'});
          return UsersPublic(users: users);
        }
        // if requestor has limitedAccess we retain only users that belong to his/her "fence"
        final usersFiltered = users
          ..retainWhere((userFound) {
            // userFound without any access are included
            // allowing managers to easily redefine their accesses
            if (userFound.permissions.limitedAccess.chainIds.ids.isNotEmpty ||
                userFound
                    .permissions.limitedAccess.boutiqueIds.ids.isNotEmpty) {
              return true;
            }
            // iterate over requestor's chains
            for (final visibleChain
                in userPermission.limitedAccess.chainIds.ids) {
              if (userFound.permissions.limitedAccess.chainIds.ids
                  .any((chainId) => chainId == visibleChain)) {
                // userFound && requestor share at least one chain
                // we iterate over the requestor's boutiques
                for (final visibleBoutiques
                    in userPermission.limitedAccess.boutiqueIds.ids) {
                  if (userFound.permissions.limitedAccess.boutiqueIds.ids
                      .any((id) => id == visibleBoutiques)) {
                    return true;
                  }
                }
              }
            }
            return false;
          });
        log.logRpcExit('readAllUsers', resultData: {
          'userCount': usersFiltered.length,
          'filter': 'limited'
        });
        return UsersPublic(users: usersFiltered);
      } on GrpcError catch (e) {
        log.logRpcError('readAllUsers', e);
        rethrow;
      }
    });
  }

  /// for web app
  /// webApp admin listens to this stream awaiting pendingDevice to be created
  /// during 2 minutes, duration arbitrarily chosen
  @override
  Future<Device> readOnePendingDevice(
      ServiceCall call, ReadDeviceBtqRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('readOnePendingDevice', requestData: {
      'chainId': request.chainId,
      'boutiqueId': request.boutiqueId
    });
    if (request.chainId.isEmpty) {
      throw GrpcError.invalidArgument('chainId cannot be empty');
    }
    if (request.boutiqueId.isEmpty) {
      throw GrpcError.invalidArgument('boutiqueId cannot be empty');
    }

    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    if (userPermission.boutiqueRights.rights.any((e) => e == Right.read) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to read boutiques/devices');
    }
    if (userPermission.isChainAccessible(request.chainId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from chain ${request.chainId}');
    }
    if (userPermission.isBoutiqueAccessible(request.boutiqueId) == false) {
      throw GrpcError.permissionDenied(
          'user does not have access to read boutique ${request.boutiqueId}');
    }

    return databaseMiddleware<Device>(_poolService, (db) async {
      final boutiqueCollection = db.collection(boutiqueCollectionName);

      /// ***Mongodb_dart context***
      /// As the change stream return a "fullDocument" and all
      /// checks are made on this document, all field names must be prefixed
      /// with "fullDocument" (see below: 'fullDocument.custId')
      ///
      /// Inside the Match stage there is the query operator "oneFrom" that corresponds to "$in"
      ///
      /// *** Note***
      /// If you use a SelectorBuilder the Match stage requires a Map,
      /// so you have to extract the map with ".map['\$query']"
      final pipeline = AggregationPipelineBuilder().addStage(Match(
          where.eq('fullDocument.chainId', request.chainId).map['\$query']));

      /// If you look for updates is better to set "fullDocument" to "updateLookup"
      /// otherwise the returned document will contain only the changed fields
      /// also, since the pipeline control is made on the document processed,
      /// If the document does not contains the field to be verified the event vill not be fired.
      /// In our case, if we do not specify 'updateLookup' the returned document
      /// will not contain the 'chainId' field and the match will not be performed (no event returned)
      final stream = boutiqueCollection.watch(pipeline,
          changeStreamOptions:
              ChangeStreamOptions(fullDocument: 'updateLookup'));

      bool pleaseClose = false;

      /// As the stream does not end until it is closed, do not use .toList()
      /// or you will wait indefinitely
      Device device = Device.create();
      Chain chainUpdated = Chain.create();
      final controller = stream.listen((changeEvent) {
        final fullDocument = changeEvent.fullDocument ?? <String, dynamic>{};

        log.debug('Detected change for chainId', extra: {
          'chainId': fullDocument['chainId'],
          'name': fullDocument['name'],
        });
        chainUpdated.mergeFromProto3Json(fullDocument,
            ignoreUnknownFields: true);

        if (chainUpdated.boutiques.isNotEmpty) {
          final boutique = chainUpdated.boutiques
              .firstWhereOrNull((b) => b.boutiqueId == request.boutiqueId);
          if (boutique != null) {
            final devices = boutique.devices.where((d) =>
                d.chainId == request.chainId &&
                d.boutiqueId == request.boutiqueId &&
                d.status == false);
            if (devices.isEmpty) {
              // another event first occured on chain, too bad really
              // since adding recursity here would be far-fetched
              // we will simply redirect webapp to devices page
            } else if (devices.length == 1) {
              device = devices.first;
            } else {
              /// latest device prevails, high chance the other ones are not pending but disabled
              devices.toList().sort(
                  (a, b) => a.timestamp.seconds.compareTo(b.timestamp.seconds));
              device = devices.first;
            }
          }
        }
        pleaseClose = true;
      });

      var waitingCount = 0;
      await Future.doWhile(() async {
        if (pleaseClose) {
          log.debug('Change detected, closing stream and db.');

          /// This is the correct way to cancel the watch subscription
          await controller.cancel();
          return false;
        }
        log.debug('Waiting for change to be detected...');
        await Future.delayed(Duration(seconds: 2));
        waitingCount++;
        if (waitingCount > 60) {
          throw GrpcError.deadlineExceeded(
              'no change on chainId ${request.chainId} for the past 2 minutes, retry');
        }
        return true;
      });
      if (device.boutiqueId.isNotEmpty) {
        log.logRpcExit('readOnePendingDevice', resultData: {
          'deviceId': device.deviceId,
          'boutiqueId': device.boutiqueId
        });
        return device;
      } else {
        throw GrpcError.notFound('no pendingDevice found');
      }
    });
  }

  @override
  Future<StatusResponse> deleteOneBoutique(
      ServiceCall call, BoutiqueRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('deleteOneBoutique', requestData: {
      'boutiqueId': request.boutique.boutiqueId,
      'chainId': request.chainId
    });
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    if (request.boutique.boutiqueId.isEmpty) {
      throw GrpcError.invalidArgument('boutiqueId cannot be empty');
    }
    if (userPermission.boutiqueRights.rights.any((e) => e == Right.delete) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to delete boutique');
    }
    if (userPermission.isChainAccessible(request.chainId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from chain ${request.chainId}');
    }

    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);

    final boutiqueIndex = chain.boutiques.indexWhere((btq) =>
        btq.chainId == request.chainId &&
        btq.boutiqueId == request.boutique.boutiqueId);
    if (boutiqueIndex == -1) {
      throw GrpcError.notFound('no boutique match found');
    }

    // Soft delete: mark as deleted instead of removing
    final boutique = chain.boutiques[boutiqueIndex];
    if (boutique.isDeleted) {
      throw GrpcError.failedPrecondition(
          'boutique ${request.boutique.boutiqueId} is already deleted');
    }

    boutique.isDeleted = true;
    boutique.boutique.isDeleted =
        true; // Sync the nested boutique isDeleted field
    boutique.deletedBy = userPermission.userId;
    boutique.boutique.deletedBy =
        userPermission.userId; // Sync the nested deletedBy field
    boutique.lastTouchTimestampUTC = DateTime.now().timestampProto;

    // update chain in db
    try {
      await _updateOneChainDBExec(chain, log: log);
      log.logRpcExit('deleteOneBoutique',
          resultData: {'boutiqueId': request.boutique.boutiqueId});
      return StatusResponse()
        ..type = StatusResponse_Type.DELETED // soft delete in fact
        ..timestamp = DateTime.now().timestampProto;
    } catch (e) {
      log.logRpcError('deleteOneBoutique', e);
      rethrow;
    }
  }

  @override
  Future<StatusResponse> restoreOneBoutique(
      ServiceCall call, BoutiqueRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('restoreOneBoutique', requestData: {
      'boutiqueId': request.boutique.boutiqueId,
      'chainId': request.chainId
    });
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;

    if (request.boutique.boutiqueId.isEmpty) {
      throw GrpcError.invalidArgument('boutiqueId cannot be empty');
    }

    // Permission check: user needs delete permission to restore
    // This makes sense: if you can delete, you can undo the deletion
    // Alternatively, could check for firm-level rights for stricter control
    if (userPermission.boutiqueRights.rights.any((e) => e == Right.delete) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to restore boutique');
    }

    if (userPermission.isChainAccessible(request.chainId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from chain ${request.chainId}');
    }

    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);

    final boutiqueIndex = chain.boutiques.indexWhere((btq) =>
        btq.chainId == request.chainId &&
        btq.boutiqueId == request.boutique.boutiqueId);

    if (boutiqueIndex == -1) {
      throw GrpcError.notFound('no boutique match found');
    }

    final boutique = chain.boutiques[boutiqueIndex];

    // Can only restore a deleted boutique
    if (!boutique.isDeleted) {
      throw GrpcError.failedPrecondition(
          'boutique ${request.boutique.boutiqueId} is not deleted - nothing to restore');
    }

    // Restore: unmark as deleted
    boutique.isDeleted = false;
    boutique.boutique.isDeleted =
        false; // Sync the nested boutique isDeleted field
    boutique.restoredBy = userPermission.userId;
    boutique.boutique.restoredBy =
        userPermission.userId; // Sync the nested restoredBy field
    boutique.lastTouchTimestampUTC = DateTime.now().timestampProto;

    // Note: deletedBy is intentionally kept for audit trail
    // Shows who deleted it originally and who restored it

    // update chain in db
    try {
      await _updateOneChainDBExec(chain, log: log);
      log.logRpcExit('restoreOneBoutique',
          resultData: {'boutiqueId': request.boutique.boutiqueId});
      return StatusResponse()
        ..type = StatusResponse_Type.UPDATED
        ..timestamp = DateTime.now().timestampProto;
    } catch (e) {
      log.logRpcError('restoreOneBoutique', e);
      rethrow;
    }
  }

  @override
  Future<StatusResponse> deleteOneChain(
      ServiceCall call, DeleteChainRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('deleteOneChain',
        requestData: {'chainId': request.chainId});
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    if (request.chainId.isEmpty) {
      throw GrpcError.invalidArgument('chainId cannot be empty');
    }
    if (userPermission.chainRights.rights.any((e) => e == Right.delete) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to delete chain');
    }
    if (userPermission.isChainAccessible(request.chainId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from chain ${request.chainId}');
    }

    if (request.chainId == userPermission.firmId) {
      // since most firms only have one founding chain and removing it has side effects
      // first chain should not be deleted
      // if the firm has multiple chains, then it could be deleted
      // this edge case will be handled by support
      // we deliberately do not want to check if multiple chains exist
      // to avoid complexity and potential bugs
      throw GrpcError.invalidArgument(
          'first chain should not be deleted to avoid data loss');
    }
    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);

    if (chain.boutiques.any((boutique) => boutique.isDeleted == false)) {
      // if the chain has active boutiques, then it cannot be deleted
      throw GrpcError.failedPrecondition(
          'chain ${request.chainId} has active boutiques, cannot be deleted, please delete boutiques first');
    }
    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final boutiqueCollection = db.collection(boutiqueCollectionName);

      try {
        await boutiqueCollection.deleteOne(where
            .eq('firmId', userPermission.firmId)
            .eq('chainId', request.chainId));
        log.logRpcExit('deleteOneChain',
            resultData: {'chainId': request.chainId});
        return StatusResponse()
          ..type = StatusResponse_Type.DELETED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        log.logRpcError('deleteOneChain', e);
        rethrow;
      }
    });
  }

  @override
  Future<BoutiqueResponse> readOneBoutique(
      ServiceCall call, BoutiqueRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('readOneBoutique', requestData: {
      'boutiqueId': request.boutique.boutiqueId,
      'chainId': request.chainId
    });
    final userPermission = isMock
        ? userPermissionIfTest ?? UserPermissions()
        : call.bearer.userPermissions;
    if (request.boutique.boutiqueId.isEmpty) {
      throw GrpcError.invalidArgument('boutiqueId cannot be empty');
    }
    if (userPermission.boutiqueRights.rights.any((e) => e == Right.read) ==
        false) {
      throw GrpcError.permissionDenied(
          'user does not have right to read boutique');
    }
    if (userPermission.isChainAccessible(request.chainId) == false) {
      throw GrpcError.permissionDenied(
          'user cannot access data from chain ${request.chainId}');
    }

    final chain =
        await _checkOneChainAndProtoIt(userPermission.firmId, request.chainId);

    final boutiqueIndex = chain.boutiques.indexWhere((btq) =>
        btq.chainId == request.chainId &&
        btq.boutiqueId == request.boutique.boutiqueId);
    if (boutiqueIndex == -1) {
      throw GrpcError.notFound('no boutique match found');
    }

    final boutique = chain.boutiques[boutiqueIndex];

    // Check if boutique is soft-deleted
    if (boutique.isDeleted) {
      throw GrpcError.notFound(
          'boutique ${request.boutique.boutiqueId} has been deleted');
    }

    // If the boutiqueId is not properly set initially, set it from the parent
    if (boutique.boutique.boutiqueId.isEmpty) {
      boutique.boutique.boutiqueId = boutique.boutiqueId;
    }

    log.logRpcExit('readOneBoutique',
        resultData: {'boutiqueId': request.boutique.boutiqueId});
    return BoutiqueResponse(
      boutique: boutique.boutique,
      logo: boutique.logo,
      logoExtension: boutique.logoExtension,
    );
  }

  /// no auth verification on this endpoint
  /// this calls WEEBI_EXPRESS `POST /api/v1/emails/send-password-reset`
  /// using the weebi_express_service_account and password
  @override
  Future<StatusResponse> requestPasswordReset(
      ServiceCall? call, PasswordResetRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('requestPasswordReset',
        requestData: {'mail': request.mail});

    if (request.mail.isEmpty) {
      throw GrpcError.invalidArgument('mail cannot be empty');
    }

    // Verify user exists
    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        final userMongo =
            await userCollection.findOne(_selectByMail(request.mail));

        if (userMongo == null) {
          // Don't reveal if email exists or not (security best practice)
          // But still log for debugging
          log.warning('Password reset requested for non-existent email',
              extra: {'mail': request.mail});
          // Return success anyway to prevent email enumeration
          return StatusResponse()
            ..type = StatusResponse_Type.SUCCESS
            ..timestamp = DateTime.now().timestampProto;
        }

        // Call weebi_express to send password reset email (fire-and-forget)
        _sendPasswordResetEmailAsync(email: request.mail);

        log.logRpcExit('requestPasswordReset');
        return StatusResponse()
          ..type = StatusResponse_Type.SUCCESS
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        log.logRpcError('requestPasswordReset', e, extra: {
          'mail': request.mail,
        });
        rethrow;
      }
    });
  }

  /// weebi_express uses [JWT] authentication when calling this endpoint [confirmPasswordReset]
  @override
  Future<StatusResponse> confirmPasswordReset(
      ServiceCall? call, PasswordResetConfirmRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('confirmPasswordReset',
        requestData: {'mail': request.mail});

    if (request.mail.isEmpty || request.newPassword.isEmpty) {
      throw GrpcError.invalidArgument('mail and newPassword are required');
    }

    // Note: Token validation is done by weebi_express before calling this RPC
    // We just need to update the password
    final passwordNewEncrypted = _checkAndEncryptPassword(request.newPassword);

    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        final userMongo =
            await userCollection.findOne(_selectByMail(request.mail));

        if (userMongo == null) {
          throw GrpcError.notFound('user with mail ${request.mail} not found');
        }

        await userCollection.update(
            _selectByMail(request.mail),
            ModifierBuilder()
                .set('password', passwordNewEncrypted)
                .set('mustChangePassword', false));

        // Revoke all web sessions for this user
        final userId = userMongo['userId'] as String?;
        if (userId != null && userId.isNotEmpty) {
          await _revokeAllUserSessions(userId, db);
        }

        log.logRpcExit('confirmPasswordReset');
        return StatusResponse()
          ..type = StatusResponse_Type.UPDATED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        log.logRpcError('confirmPasswordReset', e, extra: {
          'mail': request.mail,
        });
        rethrow;
      }
    });
  }

  @override
  Future<StatusResponse> updateSubscriberId(
      ServiceCall? call, UpdateSubscriberIdRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('updateSubscriberId', requestData: {
      'mail': request.mail,
      'subscriberId': request.subscriberId,
      'userId': request.userId.isNotEmpty ? request.userId : 'not provided',
    });

    if (request.mail.isEmpty) {
      throw GrpcError.invalidArgument('mail cannot be empty');
    }

    if (request.subscriberId.isEmpty) {
      throw GrpcError.invalidArgument('subscriberId cannot be empty');
    }

    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        // If userId is provided, use it directly for better performance
        // Otherwise, look up by email (weebi_server guarantees unique email per user)
        final userMongo = request.userId.isNotEmpty
            ? await userCollection.findOne(where.eq('userId', request.userId))
            : await userCollection.findOne(_selectByMail(request.mail));

        if (userMongo == null) {
          final identifier = request.userId.isNotEmpty
              ? 'userId ${request.userId}'
              : 'mail ${request.mail}';
          throw GrpcError.notFound('user with $identifier not found');
        }

        // Verify email matches if userId was provided (safety check, case-insensitive)
        if (request.userId.isNotEmpty &&
            (userMongo['mail'] as String?)?.toLowerCase() !=
                request.mail.trim().toLowerCase()) {
          log.warning('Email mismatch when updating subscriberId', extra: {
            'providedUserId': request.userId,
            'providedMail': request.mail,
            'foundMail': userMongo['mail'],
          });
          throw GrpcError.invalidArgument(
              'email mismatch: provided mail does not match userId');
        }

        // Update using userId (more efficient than email lookup)
        final userId = userMongo['userId'] as String;
        await userCollection.update(where.eq('userId', userId),
            ModifierBuilder().set('subscriberId', request.subscriberId));

        log.logRpcExit('updateSubscriberId');
        return StatusResponse()
          ..type = StatusResponse_Type.UPDATED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        log.logRpcError('updateSubscriberId', e, extra: {
          'mail': request.mail,
          'subscriberId': request.subscriberId,
          'userId': request.userId,
        });
        rethrow;
      }
    });
  }

  @override
  Future<StatusResponse> markEmailVerified(
      ServiceCall? call, MarkEmailVerifiedRequest request) async {
    final log = _logger.withContext(call);
    log.logRpcEntry('markEmailVerified', requestData: {
      'mail': request.mail,
      'userId': request.userId.isNotEmpty ? request.userId : 'not provided',
    });

    if (request.mail.isEmpty) {
      throw GrpcError.invalidArgument('mail cannot be empty');
    }

    return databaseMiddleware<StatusResponse>(_poolService, (db) async {
      final userCollection = db.collection(userCollectionName);

      try {
        // If userId is provided, use it directly for better performance
        // Otherwise, look up by email (weebi_server guarantees unique email per user)
        final userMongo = request.userId.isNotEmpty
            ? await userCollection.findOne(where.eq('userId', request.userId))
            : await userCollection.findOne(_selectByMail(request.mail));

        if (userMongo == null) {
          final identifier = request.userId.isNotEmpty
              ? 'userId ${request.userId}'
              : 'mail ${request.mail}';
          throw GrpcError.notFound('user with $identifier not found');
        }

        // Verify email matches if userId was provided (safety check, case-insensitive)
        if (request.userId.isNotEmpty &&
            (userMongo['mail'] as String?)?.toLowerCase() !=
                request.mail.trim().toLowerCase()) {
          log.warning('Email mismatch when marking email as verified', extra: {
            'providedUserId': request.userId,
            'providedMail': request.mail,
            'foundMail': userMongo['mail'],
          });
          throw GrpcError.invalidArgument(
              'email mismatch: provided mail does not match userId');
        }

        // Update using userId (more efficient than email lookup)
        final userId = userMongo['userId'] as String;
        await userCollection.update(where.eq('userId', userId),
            ModifierBuilder().set('emailVerificationSent', true));

        log.logRpcExit('markEmailVerified');
        return StatusResponse()
          ..type = StatusResponse_Type.UPDATED
          ..timestamp = DateTime.now().timestampProto;
      } on GrpcError catch (e) {
        log.logRpcError('markEmailVerified', e, extra: {
          'mail': request.mail,
          'userId': request.userId,
        });
        rethrow;
      }
    });
  }

  /// Sends password reset email via weebi_express service (async, non-blocking)
  /// This is fire-and-forget - errors are logged but don't affect the flow
  void _sendPasswordResetEmailAsync({required String email}) {
    final baseUrl = AppEnvironment.weebiExpressBaseUrl;
    if (baseUrl == null || baseUrl.isEmpty) {
      _logger.warning(
          'WEEBI_EXPRESS_BASE_URL not configured, skipping password reset email',
          extra: {'email': email});
      return;
    }

    // Create service account JWT token with weebi_express secret
    final expressSecret = AppEnvironment.weebiExpressJwtSecretKey;
    final jwt = JsonWebToken(secretKeyFactory: () => expressSecret);
    jwt.createPayload(
      'weebi_express_service_account',
      payload: {'userId': 'weebi_express_service_account'},
      expireIn: const Duration(hours: 1),
    );
    final token = jwt.sign();

    // Prepare request payload
    final payload = jsonEncode({
      'email': email,
    });

    // Make async HTTP request (fire-and-forget)
    final url = Uri.parse('$baseUrl/api/v1/emails/send-password-reset');
    http
        .post(
      url,
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      },
      body: payload,
    )
        .then((response) {
      if (response.statusCode == 200) {
        _logger.info('Password reset email sent successfully',
            extra: {'email': email});
      } else {
        _logger.warning('Failed to send password reset email', extra: {
          'email': email,
          'statusCode': response.statusCode,
          'response': response.body,
        });
      }
    }).catchError((error) {
      _logger.error('Error calling weebi_express send-password-reset',
          extra: {'email': email}, error: error);
    });
  }

  @override
  Future<HealthCheckWeebiResponse> healthCheck(
      ServiceCall? call, Empty request) async {
    try {
      // Check database connectivity
      final isDbHealthy = await _checkDatabaseHealth();

      // Get version information
      final versionInfo = _getVersionInfo();

      // Create version response
      final versions = ServiceVersions()
        ..server = versionInfo['server'] ?? 'unknown'
        ..protosWeebi = versionInfo['protos_weebi'] ?? 'unknown'
        ..fenceService = versionInfo['fence_service'] ?? 'unknown'
        ..modelsWeebi = versionInfo['models_weebi'] ?? 'unknown';

      // Return health check response
      return HealthCheckWeebiResponse()
        ..status = isDbHealthy ? 'healthy' : 'unhealthy'
        ..timestamp = DateTime.now().toIso8601String()
        ..databaseHealthy = isDbHealthy
        ..versions = versions;
    } catch (e) {
      _logger.error('Health check error', error: e);
      // Return unhealthy status with unknown versions
      return HealthCheckWeebiResponse()
        ..status = 'unhealthy'
        ..timestamp = DateTime.now().toIso8601String()
        ..databaseHealthy = false
        ..versions = (ServiceVersions()
          ..server = 'unknown'
          ..protosWeebi = 'unknown'
          ..fenceService = 'unknown'
          ..modelsWeebi = 'unknown');
    }
  }

  // Email-related methods removed - preserved in lib/src/mail/ folder for future use
}

void _sanitizeMongoDoc(Map<String, dynamic> doc) {
  doc.remove('_id');
  for (final key in doc.keys.toList()) {
    final value = doc[key];
    if (value is Map<String, dynamic>) {
      _sanitizeMongoDoc(value);
    } else if (value is List) {
      for (final item in value) {
        if (item is Map<String, dynamic>) {
          _sanitizeMongoDoc(item);
        }
      }
    }
    // Remove known problematic/huge fields
    if (key == 'logo') {
      doc.remove(key);
    }
  }
}
