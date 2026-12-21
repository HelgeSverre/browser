#ifndef CWEBRTCDTLS_H
#define CWEBRTCDTLS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct rtc_dtls_session rtc_dtls_session_t;
typedef enum { RTC_DTLS_CLIENT, RTC_DTLS_SERVER } rtc_dtls_role_t;
typedef enum {
  RTC_DTLS_ERROR = -1,
  RTC_DTLS_WANT_READ = 0,
  RTC_DTLS_OK = 1
} rtc_dtls_result_t;

rtc_dtls_session_t *
rtc_dtls_create(rtc_dtls_role_t role, const uint8_t *certificate,
                size_t certificate_length, const uint8_t *private_key,
                size_t private_key_length, const uint8_t *peer_fingerprint,
                size_t peer_fingerprint_length, size_t maximum_datagram_size,
                char *initialization_error,
                size_t initialization_error_capacity);
void rtc_dtls_free(rtc_dtls_session_t *session);
rtc_dtls_result_t rtc_dtls_handshake(rtc_dtls_session_t *session);
bool rtc_dtls_get_timeout(rtc_dtls_session_t *session,
                          int64_t *milliseconds_until_timeout);
rtc_dtls_result_t rtc_dtls_handle_timeout(rtc_dtls_session_t *session);
rtc_dtls_result_t rtc_dtls_receive_datagram(rtc_dtls_session_t *session,
                                            const uint8_t *datagram,
                                            size_t datagram_length);
int64_t rtc_dtls_drain_datagram(rtc_dtls_session_t *session,
                                uint8_t *destination,
                                size_t destination_capacity);
rtc_dtls_result_t rtc_dtls_write_application_data(rtc_dtls_session_t *session,
                                                  const uint8_t *payload,
                                                  size_t payload_length,
                                                  size_t *written_length);
rtc_dtls_result_t rtc_dtls_shutdown(rtc_dtls_session_t *session);
int64_t rtc_dtls_read_application_data(rtc_dtls_session_t *session,
                                       uint8_t *destination,
                                       size_t destination_capacity);
bool rtc_dtls_received_close_notify(const rtc_dtls_session_t *session);
rtc_dtls_result_t
rtc_dtls_export_srtp_keying_material(rtc_dtls_session_t *session,
                                     uint8_t *destination,
                                     size_t destination_length);
uint16_t rtc_dtls_selected_srtp_profile(const rtc_dtls_session_t *session);
// Returns the DER size when output is NULL, or bytes copied on success.
size_t rtc_dtls_peer_certificate(const rtc_dtls_session_t *session,
                                 uint8_t *output, size_t capacity);
bool rtc_dtls_is_handshake_complete(const rtc_dtls_session_t *session);
bool rtc_dtls_is_compatible_webrtc_alpn(const uint8_t *protocol,
                                        size_t protocol_length);
bool rtc_dtls_has_webrtc_alpn(const rtc_dtls_session_t *session);
const char *rtc_dtls_last_error(const rtc_dtls_session_t *session);

#ifdef __cplusplus
}
#endif

#endif
