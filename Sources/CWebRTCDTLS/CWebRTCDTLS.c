#include "CWebRTCDTLS.h"

#include <openssl/core_names.h>
#include <openssl/err.h>
#include <openssl/param_build.h>
#include <openssl/ssl.h>

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct rtc_dtls_session {
  SSL_CTX *context;
  SSL *ssl;
  uint8_t peer_fingerprint[32];
  size_t maximum_datagram_size;
  char last_error[256];
};

static int verification_index = -1;
static CRYPTO_ONCE verification_index_once = CRYPTO_ONCE_STATIC_INIT;

static void initialize_verification_index(void) {
  verification_index = SSL_get_ex_new_index(0, NULL, NULL, NULL, NULL);
}

static void write_error(char *destination, size_t destination_capacity,
                        const char *fallback) {
  if (destination == NULL || destination_capacity == 0)
    return;
  unsigned long code = ERR_get_error();
  if (code != 0)
    ERR_error_string_n(code, destination, destination_capacity);
  else
    snprintf(destination, destination_capacity, "%s", fallback);
}

static void set_error(rtc_dtls_session_t *session, const char *fallback) {
  if (session == NULL)
    return;
  write_error(session->last_error, sizeof(session->last_error), fallback);
}

static int verify_certificate(int preverified, X509_STORE_CTX *store) {
  (void)preverified;
  SSL *ssl =
      X509_STORE_CTX_get_ex_data(store, SSL_get_ex_data_X509_STORE_CTX_idx());
  if (ssl == NULL || verification_index < 0 ||
      X509_STORE_CTX_get_error_depth(store) != 0)
    return 0;
  rtc_dtls_session_t *session = SSL_get_ex_data(ssl, verification_index);
  X509 *certificate = X509_STORE_CTX_get_current_cert(store);
  unsigned char digest[EVP_MAX_MD_SIZE];
  unsigned int length = 0;
  if (session == NULL || certificate == NULL ||
      X509_digest(certificate, EVP_sha256(), digest, &length) != 1 ||
      length != 32)
    return 0;
  return CRYPTO_memcmp(digest, session->peer_fingerprint, 32) == 0;
}

static int select_alpn(SSL *ssl, const unsigned char **selected,
                       unsigned char *selected_length,
                       const unsigned char *offered,
                       unsigned int offered_length, void *argument) {
  (void)ssl;
  (void)argument;
  static const unsigned char web_rtc[] = {6, 'w', 'e', 'b', 'r', 't', 'c'};
  return SSL_select_next_proto((unsigned char **)selected, selected_length,
                               web_rtc, sizeof(web_rtc), offered,
                               offered_length) == OPENSSL_NPN_NEGOTIATED
             ? SSL_TLSEXT_ERR_OK
             : SSL_TLSEXT_ERR_NOACK;
}

static EVP_PKEY *make_private_key(const uint8_t *private_bytes,
                                  size_t private_length,
                                  const uint8_t *public_bytes,
                                  size_t public_length) {
  if (private_bytes == NULL || private_length != 32 || public_bytes == NULL ||
      public_length != 65)
    return NULL;
  EVP_PKEY *result = NULL;
  BIGNUM *scalar = BN_bin2bn(private_bytes, (int)private_length, NULL);
  EVP_PKEY_CTX *context = EVP_PKEY_CTX_new_from_name(NULL, "EC", NULL);
  OSSL_PARAM_BLD *builder = OSSL_PARAM_BLD_new();
  OSSL_PARAM *parameters = NULL;
  if (scalar == NULL || context == NULL || builder == NULL ||
      OSSL_PARAM_BLD_push_utf8_string(builder, OSSL_PKEY_PARAM_GROUP_NAME,
                                      "prime256v1", 0) != 1 ||
      OSSL_PARAM_BLD_push_BN(builder, OSSL_PKEY_PARAM_PRIV_KEY, scalar) != 1 ||
      OSSL_PARAM_BLD_push_octet_string(builder, OSSL_PKEY_PARAM_PUB_KEY,
                                       public_bytes, public_length) != 1 ||
      (parameters = OSSL_PARAM_BLD_to_param(builder)) == NULL ||
      EVP_PKEY_fromdata_init(context) <= 0 ||
      EVP_PKEY_fromdata(context, &result, EVP_PKEY_KEYPAIR, parameters) <= 0) {
    EVP_PKEY_free(result);
    result = NULL;
  }
  OSSL_PARAM_free(parameters);
  OSSL_PARAM_BLD_free(builder);
  EVP_PKEY_CTX_free(context);
  BN_clear_free(scalar);
  return result;
}

rtc_dtls_session_t *
rtc_dtls_create(rtc_dtls_role_t role, const uint8_t *certificate,
                size_t certificate_length, const uint8_t *private_key,
                size_t private_key_length, const uint8_t *peer_fingerprint,
                size_t peer_fingerprint_length, size_t maximum_datagram_size,
                char *initialization_error,
                size_t initialization_error_capacity) {
  if (initialization_error != NULL && initialization_error_capacity > 0)
    initialization_error[0] = '\0';
  if (certificate == NULL || certificate_length == 0 || private_key == NULL ||
      peer_fingerprint == NULL || peer_fingerprint_length != 32 ||
      maximum_datagram_size == 0 || maximum_datagram_size > INT_MAX) {
    write_error(initialization_error, initialization_error_capacity,
                "Invalid DTLS session parameters");
    return NULL;
  }
  rtc_dtls_session_t *session = calloc(1, sizeof(*session));
  if (session == NULL) {
    write_error(initialization_error, initialization_error_capacity,
                "Could not allocate DTLS session");
    return NULL;
  }
  const unsigned char *cursor = certificate;
  X509 *x509 = d2i_X509(NULL, &cursor, (long)certificate_length);
  EVP_PKEY *certificate_key = x509 == NULL ? NULL : X509_get_pubkey(x509);
  uint8_t public_key[65];
  size_t public_key_length = sizeof(public_key);
  EVP_PKEY *key =
      certificate_key == NULL ||
              EVP_PKEY_get_octet_string_param(
                  certificate_key, OSSL_PKEY_PARAM_PUB_KEY, public_key,
                  sizeof(public_key), &public_key_length) != 1
          ? NULL
          : make_private_key(private_key, private_key_length, public_key,
                             public_key_length);
  session->context = SSL_CTX_new(DTLS_method());
  if (x509 == NULL || key == NULL || session->context == NULL ||
      SSL_CTX_set_min_proto_version(session->context, DTLS1_2_VERSION) != 1 ||
      SSL_CTX_set_max_proto_version(session->context, DTLS1_2_VERSION) != 1 ||
      SSL_CTX_set_cipher_list(session->context,
                              "ECDHE-ECDSA-AES128-GCM-SHA256") != 1 ||
      SSL_CTX_use_certificate(session->context, x509) != 1 ||
      SSL_CTX_use_PrivateKey(session->context, key) != 1 ||
      SSL_CTX_check_private_key(session->context) != 1) {
    write_error(initialization_error, initialization_error_capacity,
                "Could not initialize DTLS identity");
    X509_free(x509);
    EVP_PKEY_free(certificate_key);
    EVP_PKEY_free(key);
    rtc_dtls_free(session);
    return NULL;
  }
  X509_free(x509);
  EVP_PKEY_free(certificate_key);
  EVP_PKEY_free(key);
  SSL_CTX_set_verify(session->context,
                     SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT,
                     verify_certificate);
  SSL_CTX_set_alpn_select_cb(session->context, select_alpn, NULL);
  SSL_CTX_set_options(session->context, SSL_OP_NO_COMPRESSION |
                                            SSL_OP_NO_QUERY_MTU |
                                            SSL_OP_NO_RENEGOTIATION);
  session->ssl = SSL_new(session->context);
  BIO *input = BIO_new(BIO_s_dgram_mem());
  BIO *output = BIO_new(BIO_s_dgram_mem());
  if (session->ssl == NULL || input == NULL || output == NULL) {
    BIO_free(input);
    BIO_free(output);
    write_error(initialization_error, initialization_error_capacity,
                "Could not create DTLS memory BIOs");
    rtc_dtls_free(session);
    return NULL;
  }
  BIO_set_mem_eof_return(input, -1);
  SSL_set_bio(session->ssl, input, output);
  if (CRYPTO_THREAD_run_once(&verification_index_once,
                             initialize_verification_index) != 1 ||
      verification_index < 0 ||
      SSL_set_ex_data(session->ssl, verification_index, session) != 1 ||
      SSL_set_mtu(session->ssl, (long)maximum_datagram_size) <= 0 ||
      SSL_set_tlsext_use_srtp(
          session->ssl, "SRTP_AES128_CM_SHA1_80:SRTP_AES128_CM_SHA1_32") != 0) {
    write_error(initialization_error, initialization_error_capacity,
                "Could not configure DTLS connection");
    rtc_dtls_free(session);
    return NULL;
  }
  static const unsigned char web_rtc[] = {6, 'w', 'e', 'b', 'r', 't', 'c'};
  if (role == RTC_DTLS_CLIENT) {
    if (SSL_set_alpn_protos(session->ssl, web_rtc, sizeof(web_rtc)) != 0) {
      write_error(initialization_error, initialization_error_capacity,
                  "Could not configure WebRTC ALPN");
      rtc_dtls_free(session);
      return NULL;
    }
    SSL_set_connect_state(session->ssl);
  } else
    SSL_set_accept_state(session->ssl);
  memcpy(session->peer_fingerprint, peer_fingerprint, 32);
  session->maximum_datagram_size = maximum_datagram_size;
  return session;
}

void rtc_dtls_free(rtc_dtls_session_t *session) {
  if (session == NULL)
    return;
  SSL_free(session->ssl);
  SSL_CTX_free(session->context);
  OPENSSL_cleanse(session, sizeof(*session));
  free(session);
}
static rtc_dtls_result_t result_for(rtc_dtls_session_t *session, int result,
                                    const char *operation) {
  if (result > 0)
    return RTC_DTLS_OK;
  int error = SSL_get_error(session->ssl, result);
  if (error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE)
    return RTC_DTLS_WANT_READ;
  set_error(session, operation);
  return RTC_DTLS_ERROR;
}
rtc_dtls_result_t rtc_dtls_handshake(rtc_dtls_session_t *session) {
  if (session == NULL || session->ssl == NULL)
    return RTC_DTLS_ERROR;
  ERR_clear_error();
  return result_for(session, SSL_do_handshake(session->ssl),
                    "DTLS handshake failed");
}
bool rtc_dtls_get_timeout(rtc_dtls_session_t *session,
                          int64_t *milliseconds_until_timeout) {
  if (session == NULL || session->ssl == NULL ||
      milliseconds_until_timeout == NULL || SSL_is_init_finished(session->ssl))
    return false;
  struct timeval timeout;
  if (DTLSv1_get_timeout(session->ssl, &timeout) != 1)
    return false;
  if (timeout.tv_sec < 0 || timeout.tv_usec < 0) {
    *milliseconds_until_timeout = 0;
    return true;
  }
  if ((uintmax_t)timeout.tv_sec > INT64_MAX / 1000) {
    *milliseconds_until_timeout = INT64_MAX;
    return true;
  }
  *milliseconds_until_timeout = (int64_t)timeout.tv_sec * 1000 +
                                (int64_t)((timeout.tv_usec + 999) / 1000);
  return true;
}
rtc_dtls_result_t rtc_dtls_handle_timeout(rtc_dtls_session_t *session) {
  if (session == NULL || session->ssl == NULL)
    return RTC_DTLS_ERROR;
  ERR_clear_error();
  long result = DTLSv1_handle_timeout(session->ssl);
  if (result < 0) {
    set_error(session, "Could not handle DTLS retransmission timeout");
    return RTC_DTLS_ERROR;
  }
  return result == 0 ? RTC_DTLS_WANT_READ : RTC_DTLS_OK;
}
rtc_dtls_result_t rtc_dtls_receive_datagram(rtc_dtls_session_t *session,
                                            const uint8_t *datagram,
                                            size_t length) {
  if (session == NULL || session->ssl == NULL || datagram == NULL ||
      length == 0 || length > INT_MAX)
    return RTC_DTLS_ERROR;
  BIO *input = SSL_get_rbio(session->ssl);
  if (input == NULL || BIO_write(input, datagram, (int)length) != (int)length) {
    set_error(session, "Could not receive DTLS datagram");
    return RTC_DTLS_ERROR;
  }
  return SSL_is_init_finished(session->ssl) ? RTC_DTLS_OK
                                            : rtc_dtls_handshake(session);
}
int64_t rtc_dtls_drain_datagram(rtc_dtls_session_t *session,
                                uint8_t *destination, size_t capacity) {
  if (session == NULL || session->ssl == NULL || destination == NULL ||
      capacity < session->maximum_datagram_size || capacity > INT_MAX)
    return -1;
  BIO *output = SSL_get_wbio(session->ssl);
  if (output == NULL || BIO_ctrl_pending(output) == 0)
    return 0;
  int count =
      BIO_read(output, destination, (int)session->maximum_datagram_size);
  if (count <= 0) {
    set_error(session, "Could not drain DTLS datagram");
    return -1;
  }
  return count;
}
rtc_dtls_result_t rtc_dtls_write_application_data(rtc_dtls_session_t *session,
                                                  const uint8_t *payload,
                                                  size_t length,
                                                  size_t *written) {
  if (session == NULL || session->ssl == NULL || payload == NULL ||
      written == NULL || length > INT_MAX ||
      !SSL_is_init_finished(session->ssl))
    return RTC_DTLS_ERROR;
  ERR_clear_error();
  size_t count = 0;
  int result = SSL_write_ex(session->ssl, payload, length, &count);
  *written = count;
  return result_for(session, result, "Could not encrypt DTLS application data");
}
rtc_dtls_result_t rtc_dtls_shutdown(rtc_dtls_session_t *session) {
  if (session == NULL || session->ssl == NULL)
    return RTC_DTLS_ERROR;
  ERR_clear_error();
  int result = SSL_shutdown(session->ssl);
  // The first shutdown call sends close_notify then reports zero while it
  // waits for the peer's acknowledgement. This is a successful partial
  // shutdown, not a transport error, and its datagram must be drained.
  if (result == 0)
    return RTC_DTLS_WANT_READ;
  return result_for(session, result, "Could not shut down DTLS");
}
int64_t rtc_dtls_read_application_data(rtc_dtls_session_t *session,
                                       uint8_t *destination, size_t capacity) {
  if (session == NULL || session->ssl == NULL || destination == NULL ||
      capacity == 0 || capacity > INT_MAX ||
      !SSL_is_init_finished(session->ssl))
    return -1;
  ERR_clear_error();
  size_t count = 0;
  int result = SSL_read_ex(session->ssl, destination, capacity, &count);
  if (result == 1)
    return (int64_t)count;
  int error = SSL_get_error(session->ssl, result);
  if (error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE ||
      error == SSL_ERROR_ZERO_RETURN)
    return 0;
  set_error(session, "Could not decrypt DTLS application data");
  return -1;
}
bool rtc_dtls_received_close_notify(const rtc_dtls_session_t *session) {
  return session != NULL && session->ssl != NULL &&
         (SSL_get_shutdown(session->ssl) & SSL_RECEIVED_SHUTDOWN) != 0;
}
rtc_dtls_result_t
rtc_dtls_export_srtp_keying_material(rtc_dtls_session_t *session,
                                     uint8_t *destination, size_t length) {
  if (session == NULL || session->ssl == NULL || destination == NULL ||
      length == 0 || !SSL_is_init_finished(session->ssl))
    return RTC_DTLS_ERROR;
  ERR_clear_error();
  if (SSL_export_keying_material(
          session->ssl, destination, length, "EXTRACTOR-dtls_srtp",
          strlen("EXTRACTOR-dtls_srtp"), NULL, 0, 0) != 1) {
    set_error(session, "Could not export DTLS-SRTP keying material");
    return RTC_DTLS_ERROR;
  }
  return RTC_DTLS_OK;
}
uint16_t rtc_dtls_selected_srtp_profile(const rtc_dtls_session_t *session) {
  if (session == NULL || session->ssl == NULL ||
      !SSL_is_init_finished(session->ssl))
    return 0;
  const SRTP_PROTECTION_PROFILE *profile =
      SSL_get_selected_srtp_profile(session->ssl);
  return profile == NULL ? 0 : profile->id;
}
bool rtc_dtls_is_handshake_complete(const rtc_dtls_session_t *session) {
  return session != NULL && session->ssl != NULL &&
         SSL_is_init_finished(session->ssl);
}
size_t rtc_dtls_peer_certificate(const rtc_dtls_session_t *session,
                                 uint8_t *output, size_t capacity) {
  if (!rtc_dtls_is_handshake_complete(session))
    return 0;
  // The verifier accepts only a single fingerprint-bound peer certificate.
  X509 *peer = SSL_get0_peer_certificate(session->ssl);
  int size = peer == NULL ? 0 : i2d_X509(peer, NULL);
  if (size <= 0)
    return 0;
  if (output != NULL &&
      (capacity < (size_t)size || i2d_X509(peer, &output) != size))
    return 0;
  return (size_t)size;
}

bool rtc_dtls_is_compatible_webrtc_alpn(const uint8_t *protocol,
                                        size_t protocol_length) {
  // RFC 8833 section 2 recommends that an endpoint willing to accept
  // `webrtc` treat a peer that lacks ALPN support as having negotiated it.
  if (protocol_length == 0)
    return true;
  static const unsigned char web_rtc[] = {'w', 'e', 'b', 'r', 't', 'c'};
  return protocol != NULL && protocol_length == sizeof(web_rtc) &&
         CRYPTO_memcmp(protocol, web_rtc, sizeof(web_rtc)) == 0;
}

bool rtc_dtls_has_webrtc_alpn(const rtc_dtls_session_t *session) {
  if (session == NULL || session->ssl == NULL ||
      !SSL_is_init_finished(session->ssl))
    return false;
  const unsigned char *protocol = NULL;
  unsigned int protocol_length = 0;
  SSL_get0_alpn_selected(session->ssl, &protocol, &protocol_length);
  return rtc_dtls_is_compatible_webrtc_alpn(protocol, protocol_length);
}
const char *rtc_dtls_last_error(const rtc_dtls_session_t *session) {
  return session == NULL ? "Invalid DTLS session" : session->last_error;
}
