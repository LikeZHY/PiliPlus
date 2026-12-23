import 'dart:async';

import 'package:PiliPlus/services/network_enhance/play_url_cache.dart';
import 'package:dio/dio.dart';
import 'package:http2/http2.dart';

class RetryInterceptor extends Interceptor {
  final Dio _client;
  final int _count;
  final int _delay;

  RetryInterceptor(this._client, this._count, this._delay);

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    if (err.requestOptions.responseType == ResponseType.stream) {
      return handler.next(err);
    }
    if (err.response != null) {
      final options = err.requestOptions;
      final status = err.response!.statusCode;
      if (options.followRedirects && options.maxRedirects > 0) {
        if (status != null && 300 <= status && status < 400) {
          var redirectUrl = err.response!.headers.value('location');
          if (redirectUrl != null) {
            var uri = Uri.parse(redirectUrl);
            if (!uri.hasScheme) {
              uri = options.uri.resolveUri(uri);
              redirectUrl = uri.toString();
            }
            (options..path = redirectUrl).maxRedirects--;
            if (status == 303) {
              options
                ..data = null
                ..method = 'GET';
            }
            _client
                .fetch(options)
                .then(
                  (i) => handler.resolve(
                    i
                      ..redirects.add(
                        RedirectRecord(status, options.method, uri),
                      )
                      ..isRedirect = true,
                  ),
                )
                .onError<DioException>((error, _) => handler.next(error));
            return;
          }
        }
      }

      // Record risk-control hit on 412/429 for playurl endpoints (never retry blindly).
      if ((status == 412 || status == 429) &&
          options.path.contains('playurl')) {
        PlayUrlCacheManager.instance.recordRiskControlHit();
        return handler.next(err);
      }

      // Bounded retry for idempotent GET requests hitting transient 502/503/504.
      if (options.method.toUpperCase() == 'GET' &&
          (status == 502 || status == 503 || status == 504) &&
          (options.extra['_rt'] ??= 0) < _count) {
        Timer(
          Duration(
            milliseconds: ++options.extra['_rt'] * _delay,
          ),
          () => _client
              .fetch(options)
              .then(handler.resolve)
              .onError<DioException>((error, _) => handler.reject(error)),
        );
        return;
      }

      return handler.next(err);
    } else {
      switch (err.type) {
        case DioExceptionType.connectionError:
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
        case DioExceptionType.unknown:
          final isReceiveTimeout = err.type == DioExceptionType.receiveTimeout;
          final isIdempotentGet =
              err.requestOptions.method.toUpperCase() == 'GET';
          if ((!isReceiveTimeout || isIdempotentGet) &&
              (err.requestOptions.extra['_rt'] ??= 0) < _count &&
              err.error
                  is! TransportConnectionException // 网络中断, 此时请求可能已经被服务器所接收
                  ) {
            Timer(
              Duration(
                milliseconds: ++err.requestOptions.extra['_rt'] * _delay,
              ),
              () => _client
                  .fetch(err.requestOptions)
                  .then(handler.resolve)
                  .onError<DioException>((error, _) => handler.reject(error)),
            );
          } else {
            handler.next(err);
          }
          return;
        default:
          return handler.next(err);
      }
    }
  }

  RetryInterceptor copyWith({Dio? client, int? count, int? delay}) =>
      .new(client ?? _client, count ?? _count, delay ?? _delay);
}
